package eu.opencloud.android.next.feature.files

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import eu.opencloud.android.next.core.database.FileBrowserDatabase
import eu.opencloud.android.next.core.database.FileBrowserStore
import eu.opencloud.android.next.core.database.ResourceEntity
import eu.opencloud.android.next.core.designsystem.localizedString
import eu.opencloud.android.next.core.model.ResourceKind
import eu.opencloud.android.next.core.network.DownloadExpectation
import eu.opencloud.android.next.core.network.OpenCloudError
import eu.opencloud.android.next.core.network.OpenCloudException
import eu.opencloud.android.next.core.network.safeMessage
import eu.opencloud.android.next.core.network.toOpenCloudError
import eu.opencloud.android.next.core.sync.AndroidNetworkStatus
import eu.opencloud.android.next.core.sync.NewFileDrafts
import eu.opencloud.android.next.core.sync.NewFileFolder
import eu.opencloud.android.next.core.sync.TextDraft
import eu.opencloud.android.next.core.sync.TextDraftStore
import eu.opencloud.android.next.core.sync.publishNewFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

class TextEditorViewModel(
    application: Application,
) : AndroidViewModel(application) {
    private val store = FileBrowserStore(FileBrowserDatabase.create(application))
    private val drafts = TextDraftStore(application)
    private val newFiles = NewFileDrafts(application, store)
    private var newFileFolder: NewFileFolder? = null
    private val writes = Mutex()
    private var saveJob: Job? = null
    private var opened = false
    private var cleanText: String? = null
    private var pendingCopy: PendingDocumentCopy? = null
    private val mutableState = MutableStateFlow(TextEditorState())
    val state = mutableState.asStateFlow()

    fun load(
        account: String,
        space: String,
        resource: String,
    ) {
        if (opened) return
        opened = true
        mutableState.value = TextEditorState()
        viewModelScope.launch {
            runCatching {
                withContext(Dispatchers.IO) {
                    requireNotNull(store.account(account))
                    val item = requireNotNull(store.resource(account, space, resource))
                    val loaded = loadTextEditorState(getApplication(), item, drafts)
                    cleanText = loaded.draft?.takeUnless { it.hasPendingEdits || it.queuedId != null }?.text
                    mutableState.value = loaded
                }
            }.onFailure { failure(it) }
        }
    }

    internal fun loadNewFile(
        folder: NewFileFolder,
        id: String,
    ) {
        if (opened) return
        opened = true
        newFileFolder = folder
        mutableState.value = TextEditorState(newFile = true)
        viewModelScope.launch {
            runCatching {
                withContext(Dispatchers.IO) { newFiles.load(folder, id) }
            }.onSuccess { draft ->
                mutableState.value = TextEditorState(draft, busy = false, newFile = true)
            }.onFailure(::failure)
        }
    }

    fun edit(text: String) {
        val draft = state.value.draft ?: return
        if (!state.value.canEdit || text == draft.text) return
        if (text.toByteArray().size > TextDraftStore.MAX_TEXT_BYTES) {
            mutableState.value =
                state.value.copy(
                    error =
                        getApplication<Application>().localizedString(R.string.document_text_too_large),
                )
        } else {
            mutableState.value =
                state.value.copy(
                    draft = draft.copy(text = text, hasPendingEdits = cleanText != text),
                    savingDraft = true,
                    error = null,
                    newFileSavedOffline = false,
                    savedCopy = null,
                )
            saveJob?.cancel()
            saveJob =
                viewModelScope.launch {
                    delay(250)
                    persist()
                }
        }
    }

    private suspend fun persist() {
        runCatching {
            val draft = state.value.draft
            val folder = newFileFolder
            if (draft != null) {
                withContext(Dispatchers.IO) {
                    writes.withLock {
                        if (folder == null) drafts.save(draft) else newFiles.save(folder, draft)
                    }
                }
            }
            mutableState.value = state.value.copy(savingDraft = false, error = null)
        }.onFailure { failure(it) }
    }

    fun save(
        onPublished: () -> Unit = {},
        onSavedOffline: () -> Unit = {},
    ) {
        val draft = state.value.draft ?: return
        if (!state.value.canEdit) return
        val folder = newFileFolder
        if (folder == null) {
            queueExistingFile(draft, onPublished)
        } else {
            saveNewFile(folder, draft, onPublished, onSavedOffline)
        }
    }

    fun saveAs(
        name: String,
        onPublished: () -> Unit,
    ) {
        val current = state.value
        val draft = current.draft ?: return
        if (!current.canEdit || name.equals(draft.name, ignoreCase = true)) return
        mutableState.value = current.copy(busy = true, error = null, savedCopy = null)
        viewModelScope.launch {
            // The original's local draft remains independent of the new file.
            saveJob?.join()
            runCatching { withContext(Dispatchers.IO) { saveCopy(draft, name) } }
                .onSuccess { copy ->
                    mutableState.value = state.value.copy(busy = false, savedCopy = copy)
                    if (!copy.offline) onPublished()
                }.onFailure(::failure)
        }
    }

    private suspend fun saveCopy(
        source: TextDraft,
        name: String,
    ): SavedDocumentCopy {
        val folder = newFileFolder ?: originalFolder(source, name)
        val mimeType = source.name.documentType()?.mimeType ?: source.mimeType ?: "text/plain"
        val previous = pendingCopy?.takeIf { it.folder == folder && it.draft.name == name }?.draft
        val copy =
            if (previous != null) {
                previous.copy(text = source.text).also { newFiles.save(folder, it) }
            } else {
                newFiles.create(folder, name, mimeType, source.text)
            }
        pendingCopy = PendingDocumentCopy(folder, copy)
        if (!AndroidNetworkStatus(getApplication()).isConnected()) {
            return SavedDocumentCopy(copy.name, offline = true)
        }
        publishNewFile(getApplication(), store, folder, copy)
        newFiles.discard(folder, copy)
        pendingCopy = null
        return SavedDocumentCopy(copy.name, offline = false)
    }

    private suspend fun originalFolder(
        source: TextDraft,
        copyName: String,
    ): NewFileFolder {
        val item =
            store.resource(source.accountId, source.spaceId, source.resourceId)
                ?: throw OpenCloudException(OpenCloudError.NotFound)
        val parentId = item.parentId
        val parentPath =
            if (parentId == null) {
                ""
            } else {
                store.resource(item.accountId, item.spaceId, parentId)?.path
            }
        val expectedParentPath = item.path.substringBeforeLast('/', "")
        if (parentPath?.trimEnd('/') != expectedParentPath || copyName.equals(item.name, ignoreCase = true)) {
            throw OpenCloudException(OpenCloudError.PreconditionFailed)
        }
        return NewFileFolder(item.accountId, item.spaceId, parentId)
    }

    private fun queueExistingFile(
        draft: TextDraft,
        onQueued: () -> Unit,
    ) {
        mutableState.value = state.value.copy(busy = true, error = null)
        viewModelScope.launch {
            saveJob?.cancelAndJoin()
            runCatching {
                val queued = withContext(Dispatchers.IO) { writes.withLock { drafts.submit(draft) } }
                mutableState.value = state.value.copy(draft = queued, busy = false, savingDraft = false)
            }.onSuccess {
                onQueued()
            }.onFailure {
                // Submission may have persisted its identity before scheduling failed.
                val persisted =
                    withContext(Dispatchers.IO) {
                        drafts.read(draft.accountId, draft.spaceId, draft.resourceId)
                    }
                mutableState.value = state.value.copy(draft = persisted ?: draft)
                failure(it)
            }
        }
    }

    private fun saveNewFile(
        folder: NewFileFolder,
        draft: TextDraft,
        onPublished: () -> Unit,
        onSavedOffline: () -> Unit,
    ) {
        mutableState.value = state.value.copy(busy = true, error = null)
        viewModelScope.launch {
            saveJob?.cancelAndJoin()
            runCatching {
                withContext(Dispatchers.IO) {
                    writes.withLock {
                        newFiles.save(folder, draft)
                        if (!AndroidNetworkStatus(getApplication()).isConnected()) return@withLock false
                        publishNewFile(getApplication(), store, folder, draft)
                        newFiles.discard(folder, draft)
                        true
                    }
                }
            }.onSuccess { published ->
                if (published) {
                    opened = false
                    mutableState.value = TextEditorState()
                    onPublished()
                } else {
                    mutableState.value = state.value.copy(busy = false, savingDraft = false, newFileSavedOffline = true)
                    onSavedOffline()
                }
            }.onFailure(::failure)
        }
    }

    fun close(onClose: () -> Unit) {
        if (state.value.busy && state.value.draft != null) return
        viewModelScope.launch {
            saveJob?.cancelAndJoin()
            persist()
            if (state.value.error == null || state.value.draft == null) {
                opened = false
                cleanText = null
                pendingCopy = null
                onClose()
            }
        }
    }

    fun refresh() {
        val draft = state.value.draft ?: return
        viewModelScope.launch {
            runCatching {
                val updated = withContext(Dispatchers.IO) { writes.withLock { drafts.resume(draft) } }
                cleanText = updated.takeUnless { it.hasPendingEdits || it.queuedId != null }?.text
                mutableState.value = state.value.copy(draft = updated, error = null)
            }.onFailure { failure(it) }
        }
    }

    fun resumeDraft() {
        mutableState.value = state.value.copy(chooseDraft = false)
    }

    fun discard(onClose: () -> Unit) {
        val draft = state.value.draft ?: return
        if (state.value.busy || draft.queuedId != null) return
        mutableState.value = state.value.copy(busy = true)
        viewModelScope.launch {
            saveJob?.cancelAndJoin()
            runCatching {
                val folder = newFileFolder
                withContext(Dispatchers.IO) {
                    writes.withLock {
                        if (folder == null) drafts.discard(draft) else newFiles.discard(folder, draft)
                    }
                }
                opened = false
                cleanText = null
                pendingCopy = null
                mutableState.value = TextEditorState()
                onClose()
            }.onFailure { failure(it) }
        }
    }

    private fun failure(error: Throwable) {
        if (error is kotlinx.coroutines.CancellationException) throw error
        val message =
            if (error is java.nio.charset.CharacterCodingException) {
                getApplication<Application>().localizedString(R.string.document_not_utf8)
            } else {
                error.toOpenCloudError().safeMessage(getApplication())
            }
        mutableState.value = state.value.copy(busy = false, savingDraft = false, error = message)
    }
}

data class TextEditorState(
    val draft: TextDraft? = null,
    val busy: Boolean = true,
    val savingDraft: Boolean = false,
    val error: String? = null,
    val serverChanged: Boolean = false,
    val chooseDraft: Boolean = false,
    val newFile: Boolean = false,
    val newFileSavedOffline: Boolean = false,
    val savedCopy: SavedDocumentCopy? = null,
) {
    val canEdit: Boolean get() = !busy && !chooseDraft && draft?.let { it.queuedId == null } == true

    val needsSaveConfirmation: Boolean
        get() = canEdit && if (newFile) !newFileSavedOffline else draft?.hasPendingEdits == true
}

data class SavedDocumentCopy(
    val name: String,
    val offline: Boolean,
)

private data class PendingDocumentCopy(
    val folder: NewFileFolder,
    val draft: TextDraft,
)

internal fun canEditText(resource: ResourceEntity): Boolean {
    val supported =
        resource.mimeType?.startsWith("text/") == true ||
            resource.name.substringAfterLast('.').lowercase() in
            setOf("txt", "md", "markdown", "ocnote", "json", "xml", "yaml", "yml", "csv", "log", "ini", "conf")
    val editableVersion = DownloadExpectation(resource.sizeBytes, resource.eTag).strongETag != null
    if (!supported || !editableVersion) return false
    return resource.kind == ResourceKind.FILE && resource.sizeBytes in 0L..TextDraftStore.MAX_TEXT_BYTES.toLong()
}
