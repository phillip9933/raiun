package eu.opencloud.android.next.ui

import android.app.Application
import eu.opencloud.android.next.core.sync.VaultExternalCopyLease
import eu.opencloud.android.next.core.sync.VaultExternalCopyStore
import eu.opencloud.android.next.core.sync.VaultFolder
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream

/** The lifecycle remains the authority for route/session admission, generation and the operation job. */
internal interface VaultPreviewActionOwner {
    fun isCurrent(
        opened: VaultRouteSession,
        token: Long,
        account: String,
    ): Boolean

    fun nextGeneration(): Long

    fun trackOperation(job: Job)

    suspend fun revalidateSource(
        opened: VaultRouteSession,
        expected: VaultFolder,
    ): VaultFolder

    fun reloadContents(
        opened: VaultRouteSession,
        token: Long,
        account: String,
    )

    fun reportFailure(
        failure: Exception,
        fallback: VaultRouteError,
        context: VaultFailureContext,
    )
}

/**
 * Owns preview action execution, edit buffers and unhanded plaintext leases. It uses the route's
 * operation lifetime; it never acquires, retains independently or replaces a session or key.
 */
internal class VaultPreviewActions(
    private val application: Application,
    private val ioDispatcher: CoroutineDispatcher,
    private val scope: CoroutineScope,
    private val mutableState: MutableStateFlow<VaultRouteState>,
    private val previewContent: VaultPreviewContent,
    private val owner: VaultPreviewActionOwner,
) {
    fun openWith(
        request: VaultExternalHandoffRequest,
        onReady: (VaultExternalCopyLease) -> Unit,
    ) {
        mutableState.value = mutableState.value.copy(loading = true, error = null)
        owner.trackOperation(scope.launch { createExternalHandoff(request, onReady) })
    }

    @Suppress("TooGenericExceptionCaught") // Download, storage and Android launcher failures become safe UI state.
    private suspend fun createExternalHandoff(
        request: VaultExternalHandoffRequest,
        onReady: (VaultExternalCopyLease) -> Unit,
    ) {
        var lease: VaultExternalCopyLease? = null
        try {
            val current = refreshExternalHandoffSource(request) ?: return
            withContext(ioDispatcher) {
                lease =
                    VaultExternalCopyStore.create(
                        application,
                        current.name,
                        eu.opencloud.android.next.core.model
                            .fileMimeType(current.name, current.contentType),
                    ) { sink -> request.session.download(current, sink, Long.MAX_VALUE) }
            }
            if (!owner.isCurrent(request.session, request.token, request.account)) return
            mutableState.value = mutableState.value.copy(loading = false)
            onReady(requireNotNull(lease))
            lease = null // The external-launch owner now cleans up on return or expiry.
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (owner.isCurrent(request.session, request.token, request.account)) {
                mutableState.value = mutableState.value.copy(loading = false)
                owner.reportFailure(
                    failure,
                    VaultRouteError.PREVIEW,
                    VaultFailureContext(request.token, request.account, true),
                )
            }
        } finally {
            lease?.cleanup()
        }
    }

    private suspend fun refreshExternalHandoffSource(request: VaultExternalHandoffRequest): VaultFolder? {
        val current = owner.revalidateSource(request.session, request.remote)
        if (!owner.isCurrent(request.session, request.token, request.account)) return null
        previewContent.refreshSource(request.remote, current)
        return current
    }

    @Suppress("TooGenericExceptionCaught") // Server, stream and crypto failures share cancellation-safe cleanup.
    fun saveText(
        preview: VaultRoutePreview,
        bytes: ByteArray,
        offset: Long? = null,
        length: Long = 0,
        copyName: String? = null,
    ) {
        val request = previewContent.loadedRequest
        val backing = preview.backing
        val rangeValid = validPreviewTextRange(backing, offset, length, bytes.size, copyName != null)
        if (request == null || !canSavePreview(preview, request) || !rangeValid) {
            bytes.fill(0)
            return
        }
        val validCopyName = copyName == null || validVaultTextCopyName(copyName, request.remoteEntry.name)
        if (!validEditableText(bytes) || !validCopyName) {
            bytes.fill(0)
            mutableState.value = mutableState.value.copy(previewSaveError = VaultRouteError.OPERATION)
            return
        }
        // A failed create leaves the issued source version available for the editor.
        val token = if (copyName == null) owner.nextGeneration() else request.token
        val range = offset?.let { PreviewTextRange(requireNotNull(backing), it, length) }
        mutableState.value = mutableState.value.copy(previewSaving = true, previewSaveError = null)
        val saveJob =
            scope.launch {
                try {
                    withContext(ioDispatcher) {
                        queueText(request, copyName, range, bytes)
                    }
                    if (!owner.isCurrent(request.session, token, request.account)) return@launch
                    mutableState.value =
                        mutableState.value.copy(queuedUploadCount = mutableState.value.queuedUploadCount + 1)
                    previewContent.clear()
                    mutableState.value = mutableState.value.copy(preview = null, loading = true, error = null)
                    owner.reloadContents(request.session, token, request.account)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    reportTextSaveFailure(request, token, preview, replacing = copyName == null, failure = failure)
                } finally {
                    bytes.fill(0)
                }
            }
        // Also covers cancellation before the launched coroutine has entered its try/finally.
        saveJob.invokeOnCompletion { bytes.fill(0) }
        owner.trackOperation(saveJob)
    }

    private fun reportTextSaveFailure(
        request: VaultPreviewRequest,
        token: Long,
        preview: VaultRoutePreview,
        replacing: Boolean,
        failure: Exception,
    ) {
        if (!owner.isCurrent(request.session, token, request.account)) return
        // A replacement may have consumed the source version before delivery failed.
        if (replacing) previewContent.forgetRequest()
        mutableState.value =
            mutableState.value.copy(
                preview = if (replacing) preview.copy(editable = false) else preview,
                previewSaving = false,
                previewSaveError = classifyVaultFailure(failure, VaultRouteError.OPERATION),
            )
        owner.reportFailure(
            failure,
            VaultRouteError.OPERATION,
            VaultFailureContext(token, request.account, lockOnRevocation = true),
        )
    }

    private suspend fun queueText(
        request: VaultPreviewRequest,
        copyName: String?,
        range: PreviewTextRange?,
        bytes: ByteArray,
    ) {
        val input =
            if (range == null) {
                ByteArrayInputStream(bytes)
            } else {
                EncryptedTextReplacementStream(range.backing.inputStream(), range.offset, range.length, bytes)
            }
        input.use {
            val total = range?.let { it.backing.size - it.length + bytes.size } ?: bytes.size.toLong()
            if (copyName == null) {
                request.session.queueReplacement(request.remoteEntry, it, total)
            } else {
                val parent =
                    request.remoteEntry.path
                        .trim('/')
                        .substringBeforeLast('/', "")
                request.session.queueUpload(parent, copyName, it, total, null)
            }
        }
    }

    private fun validPreviewTextRange(
        backing: EncryptedPreviewBacking?,
        offset: Long?,
        length: Long,
        replacementSize: Int,
        creatingCopy: Boolean,
    ): Boolean {
        if (offset == null) return !creatingCopy || (backing == null && length == 0L)
        return runCatching {
            val size = requireNotNull(backing).size
            offset >= 0 &&
                length >= 0 &&
                offset <= size &&
                length <= size - offset &&
                replacementSize.toLong() <= Long.MAX_VALUE - (size - length)
        }.getOrDefault(false)
    }

    private fun canSavePreview(
        preview: VaultRoutePreview,
        request: VaultPreviewRequest,
    ): Boolean =
        mutableState.value.mode == VaultRouteMode.CONTENTS &&
            !mutableState.value.loading &&
            !mutableState.value.previewSaving &&
            mutableState.value.preview === preview &&
            preview.editable &&
            preview.kind == VaultPreviewKind.TEXT &&
            !request.session.isOffline &&
            owner.isCurrent(request.session, request.token, request.account)
}

private data class PreviewTextRange(
    val backing: EncryptedPreviewBacking,
    val offset: Long,
    val length: Long,
)

internal data class VaultExternalHandoffRequest(
    val session: VaultRouteSession,
    val account: String,
    val remote: VaultFolder,
    val token: Long,
)

internal fun validVaultTextCopyName(
    name: String,
    sourceName: String,
): Boolean =
    name.length in 1..255 &&
        name.isNotBlank() &&
        name == name.trim() &&
        name != sourceName &&
        name != "." &&
        name != ".." &&
        name.none { it == '/' || it == '\\' || it.isISOControl() } &&
        Charsets.UTF_8.newEncoder().canEncode(name)
