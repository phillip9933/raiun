package eu.opencloud.android.next.core.sync

import android.content.Context
import eu.opencloud.android.next.core.database.AccountEntity
import eu.opencloud.android.next.core.database.FileBrowserStore
import eu.opencloud.android.next.core.network.ContentFingerprint
import eu.opencloud.android.next.core.network.HttpClients
import eu.opencloud.android.next.core.network.OpenCloudError
import eu.opencloud.android.next.core.network.OpenCloudException
import eu.opencloud.android.next.core.network.TransferClient
import eu.opencloud.android.next.core.network.VaultDavClient
import eu.opencloud.android.next.core.network.VaultDavEntry
import eu.opencloud.android.next.core.security.AccountSessions
import eu.opencloud.android.next.core.security.AppLock
import eu.opencloud.android.next.core.security.TlsPolicy
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import okhttp3.OkHttpClient

/** Create only. A failed or ambiguous response leaves the local draft available for recovery. */
suspend fun publishNewFile(
    context: Context,
    store: FileBrowserStore,
    folder: NewFileFolder,
    draft: TextDraft,
) = NewFilePublication(context, store).publish(folder, draft)

internal class NewFilePublication(
    private val context: Context,
    private val store: FileBrowserStore,
    private val authorizationFor: (
        AccountEntity,
    ) -> String = { WorkerAuthorizationProvider(context).authorization(it) },
    private val clientFor: (
        AccountEntity,
    ) -> OkHttpClient = { TlsPolicy(context).applyTo(HttpClients.newClient(), it.serverUrl) },
    private val accountLeaseFor: (String) -> () -> Boolean = { AccountSessions.get(context).beginLease(it) },
) {
    suspend fun publish(
        folder: NewFileFolder,
        draft: TextDraft,
    ) {
        check(folder.accountId == draft.accountId && folder.spaceId == draft.spaceId && draft.baseETag.isEmpty())
        val account =
            store.account(folder.accountId)?.takeIf { it.isActive }
                ?: publicationDenied()
        val space =
            store.space(folder.accountId, folder.spaceId)?.takeIf { it.type in setOf("personal", "project") }
                ?: publicationDenied()
        val appPermit = AppLock(context).beginAppAction()
        val accountPermit = accountLeaseFor(account.id)
        val coroutine = currentCoroutineContext()
        val checkActive = {
            coroutine.ensureActive()
            if (!appPermit() || !accountPermit()) publicationDenied()
        }
        val name = draft.name.requireValidSegment()
        // Resolve moves by the stable parent ID, then prove that ID at the current server path.
        val expectedParentPath =
            folder.parentId?.let { id ->
                store.resource(account.id, space.driveId, id)?.path
                    ?: throw OpenCloudException(OpenCloudError.NotFound)
            }
        val parentPath = expectedParentPath ?: "/"
        val destinationPath = "${parentPath.trimEnd('/')}/$name"
        store.requireAllowedFolderDestination(
            account.id,
            space.driveId,
            folder.parentId,
            expectedParentPath,
            destinationPath,
        )
        checkActive()
        val root = webDavRoot(space)
        val client = clientFor(account)
        val authorization = authorizationFor(account)
        val dav = VaultDavClient(client)
        val transfer = TransferClient(client)
        val bytes = draft.text.toByteArray()
        try {
            require(bytes.size <= TextDraftStore.MAX_TEXT_BYTES)
            withRequestCancellation(
                cancelRequests = {
                    dav.cancelRequests()
                    transfer.cancelRequests()
                },
                isOwned = { appPermit() && accountPermit() },
            ) {
                val parent = dav.statResource(root, parentPath.removePrefix("/"), authorization)
                parent.requireOrdinaryParent(folder.parentId)
                store.requireAllowedFolderDestination(
                    account.id,
                    space.driveId,
                    folder.parentId,
                    expectedParentPath,
                    destinationPath,
                )
                checkActive()
                val destination = root.mutationChildUrl(destinationPath)
                val size = bytes.size.toLong()
                val fingerprint = bytes.inputStream().use { ContentFingerprint.read(it, size, checkActive) }
                transfer.upload(
                    destination,
                    authorization,
                    draft.mimeType,
                    size,
                    false,
                    { bytes.inputStream() },
                ) { checkActive() }
                transfer.verifyUpload(
                    destination,
                    authorization,
                    fingerprint,
                    useServerChecksum = true,
                    checkActive = checkActive,
                )
                checkActive()
            }
        } finally {
            bytes.fill(0)
        }
    }
}

private fun VaultDavEntry.requireOrdinaryParent(expectedId: String?) {
    val ordinaryFolder = isFolder && !isVaultMarker && !rawName.endsWith(".vault")
    val matchesIdentity = expectedId == null || expectedId == id
    if (!ordinaryFolder || !matchesIdentity) throw OpenCloudException(OpenCloudError.PreconditionFailed)
}

private fun publicationDenied(): Nothing = throw OpenCloudException(OpenCloudError.AccessDenied)
