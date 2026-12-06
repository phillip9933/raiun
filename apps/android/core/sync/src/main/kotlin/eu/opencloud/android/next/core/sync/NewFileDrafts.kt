package eu.opencloud.android.next.core.sync

import android.content.Context
import android.util.AtomicFile
import eu.opencloud.android.next.core.database.FileBrowserDatabase
import eu.opencloud.android.next.core.database.FileBrowserStore
import eu.opencloud.android.next.core.model.cacheIdentity
import eu.opencloud.android.next.core.network.OpenCloudError
import eu.opencloud.android.next.core.network.OpenCloudException
import eu.opencloud.android.next.core.security.AppLock
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONException
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID

/** An unpublished document belongs to the directory where it was first created. */
data class NewFileFolder(
    val accountId: String,
    val spaceId: String,
    val parentId: String?,
)

data class NewFileDraftEntry(
    val id: String,
    val name: String,
)

data class NewFileDraftInventory(
    val entries: List<NewFileDraftEntry>,
    val hasUnreadableDrafts: Boolean,
)

class NewFileDrafts(
    private val context: Context,
    private val store: FileBrowserStore = FileBrowserStore(FileBrowserDatabase.create(context)),
) {
    suspend fun create(
        folder: NewFileFolder,
        name: String,
        mime: String,
        text: String,
    ): TextDraft =
        gate.withLock {
            requireAccount(folder)
            val space = store.space(folder.accountId, folder.spaceId)
            if (space?.type !in setOf("personal", "project")) throw OpenCloudException(OpenCloudError.AccessDenied)
            val parentPath = folder.parentId?.let { store.resource(folder.accountId, folder.spaceId, it)?.path }
            val destination = "${parentPath?.trimEnd('/').orEmpty()}/${name.requireValidSegment()}"
            store.requireAllowedFolderDestination(
                folder.accountId,
                folder.spaceId,
                folder.parentId,
                parentPath,
                destination,
            )
            TextDraft(
                folder.accountId,
                folder.spaceId,
                UUID.randomUUID().toString(),
                destination,
                name,
                mime,
                baseETag = "",
                text = text,
            ).also { write(folder, it) }
        }

    suspend fun inventory(folder: NewFileFolder): NewFileDraftInventory =
        gate.withLock {
            requireAccount(folder)
            val ids =
                directory(folder)
                    .listFiles()
                    .orEmpty()
                    .map { it.name.substringBefore('.') }
                    .distinct()
                    .filter { id ->
                        try {
                            UUID.fromString(id).toString() == id
                        } catch (_: IllegalArgumentException) {
                            false
                        }
                    }
            var unreadable = false
            val entries =
                ids
                    .mapNotNull { id ->
                        val result =
                            runCatching { read(folder, id) }.getOrElse { error ->
                                if (error !is IOException &&
                                    error !is JSONException &&
                                    error !is IllegalArgumentException
                                ) {
                                    throw error
                                }
                                unreadable = true
                                null
                            }
                        result?.let { NewFileDraftEntry(id, it.name) }
                    }.sortedBy { it.name.lowercase() }
            NewFileDraftInventory(entries, unreadable)
        }

    suspend fun load(
        folder: NewFileFolder,
        id: String,
    ): TextDraft =
        gate.withLock {
            requireAccount(folder)
            requireNotNull(read(folder, id))
        }

    suspend fun save(
        folder: NewFileFolder,
        draft: TextDraft,
    ) = gate.withLock {
        requireAccount(folder)
        val before = requireNotNull(read(folder, draft.resourceId))
        val name = draft.name.requireValidSegment()
        check(draft.path == "${before.path.substringBeforeLast('/')}/$name")
        check(draft.mimeType == before.mimeType)
        write(folder, draft)
    }

    suspend fun discard(
        folder: NewFileFolder,
        draft: TextDraft,
    ) = gate.withLock {
        requireAccount(folder)
        requireBinding(folder, draft)
        val target = file(folder, draft.resourceId)
        target.delete()
        check(!hasSavedAtomicFile(target)) { "The draft could not be discarded." }
    }

    private suspend fun requireAccount(folder: NewFileFolder) {
        if (!AppLock(context).canOpenApp() || store.account(folder.accountId)?.isActive != true) {
            throw OpenCloudException(OpenCloudError.AccessDenied)
        }
    }

    private fun requireBinding(
        folder: NewFileFolder,
        draft: TextDraft,
    ) {
        check(draft.accountId == folder.accountId && draft.spaceId == folder.spaceId && draft.baseETag.isEmpty())
    }

    private fun read(
        folder: NewFileFolder,
        id: String,
    ): TextDraft? {
        val source = file(folder, id)
        if (!hasSavedAtomicFile(source)) return null
        val value =
            JSONObject(
                readSavedAtomicFile(source, TextDraftStore.MAX_TEXT_BYTES * 6L + 16_384).toString(Charsets.UTF_8),
            )
        return TextDraft(
            folder.accountId,
            folder.spaceId,
            id,
            value.getString("path"),
            value.getString("name"),
            value.getString("mime"),
            baseETag = "",
            text = value.getString("text"),
        )
    }

    private fun write(
        folder: NewFileFolder,
        draft: TextDraft,
    ) {
        requireBinding(folder, draft)
        require(draft.text.toByteArray().size <= TextDraftStore.MAX_TEXT_BYTES)
        val value =
            JSONObject()
                .put("name", draft.name)
                .put("path", draft.path)
                .put("mime", requireNotNull(draft.mimeType))
                .put("text", draft.text)
        val target = file(folder, draft.resourceId)
        target.baseFile.parentFile?.mkdirs()
        val output = target.startWrite()
        try {
            output.write(value.toString().toByteArray())
            target.finishWrite(output)
        } catch (failure: IOException) {
            target.failWrite(output)
            throw failure
        }
    }

    private fun directory(folder: NewFileFolder): File {
        val account = cacheIdentity(folder.accountId)
        val space = cacheIdentity(folder.spaceId)
        val parent = cacheIdentity(folder.parentId ?: "")
        return File(context.noBackupFilesDir, "text-drafts/$account/$space/new-files/$parent")
    }

    private fun file(
        folder: NewFileFolder,
        id: String,
    ): AtomicFile {
        require(UUID.fromString(id).toString() == id)
        return AtomicFile(File(directory(folder), "$id.json"))
    }

    companion object {
        private val gate = Mutex()

        internal suspend fun coordinateAccountRemoval(remove: suspend () -> Unit) = gate.withLock { remove() }
    }
}
