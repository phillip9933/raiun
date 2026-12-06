package eu.opencloud.android.next.core.sync

import android.content.Context
import android.graphics.drawable.Icon
import android.net.Uri
import eu.opencloud.android.next.core.database.FileBrowserDatabase
import eu.opencloud.android.next.core.database.FileBrowserStore
import eu.opencloud.android.next.core.database.ResourceEntity
import eu.opencloud.android.next.core.model.ResourceKind
import eu.opencloud.android.next.core.security.AccountSessions
import eu.opencloud.android.next.core.security.AppLock
import java.security.MessageDigest

data class FileShortcutTarget(
    val account: String,
    val space: String,
    val file: String,
) {
    fun uri(): Uri =
        Uri
            .Builder()
            .scheme(FolderShortcutTarget.SCHEME)
            .authority("file")
            .appendPath("v1")
            .appendPath(account)
            .appendPath(space)
            .appendPath(file)
            .build()

    fun shortcutId(): String =
        "file-" +
            MessageDigest
                .getInstance("SHA-256")
                .digest(uri().toString().toByteArray())
                .joinToString("") { "%02x".format(it) }

    companion object {
        fun parse(value: String?): FileShortcutTarget? {
            if (value == null || value.length > 150_000) return null
            val uri = Uri.parse(value)
            val hasFileRoute = uri.scheme == FolderShortcutTarget.SCHEME && uri.encodedAuthority == "file"
            val hasNoExtras = uri.encodedQuery == null && uri.encodedFragment == null
            val parts = uri.pathSegments
            val hasValidPath = parts.size == 4 && parts[0] == "v1" && parts.drop(1).all(::validIdentifier)
            return if (hasFileRoute && hasNoExtras && hasValidPath) {
                FileShortcutTarget(parts[1], parts[2], parts[3]).takeIf { it.uri().toString() == value }
            } else {
                null
            }
        }

        private fun validIdentifier(value: String): Boolean =
            value.isNotBlank() && value.length <= 4096 && value.none(Char::isISOControl)
    }
}

class FileShortcuts(
    private val context: Context,
) {
    private val store = FileBrowserStore(FileBrowserDatabase.create(context))

    suspend fun resolve(target: FileShortcutTarget): ResourceEntity {
        val permit = AppLock(context).beginAppAction()
        val account = AccountSessions.get(context).beginLease(target.account)
        check(permit() && account())
        val space = requireNotNull(store.space(target.account, target.space))
        require(space.type in setOf("personal", "project"))
        val resource = requireNotNull(store.resource(target.account, target.space, target.file))
        require(resource.kind == ResourceKind.FILE)
        return store.requireCurrentMutableResource(resource, false).also { check(permit() && account()) }
    }

    suspend fun pin(resource: ResourceEntity): Boolean {
        require(resource.kind == ResourceKind.FILE)
        val target = FileShortcutTarget(resource.accountId, resource.spaceId, resource.remoteId)
        val uri = target.uri()
        require(FileShortcutTarget.parse(uri.toString()) == target)
        val permit = AppLock(context).beginAppAction()
        val account = AccountSessions.get(context).beginLease(target.account)
        val current = resolve(target)
        check(permit() && account())
        return pinLauncherShortcut(
            context,
            target.shortcutId(),
            current.name,
            uri,
            icon = Icon.createWithResource(context, context.applicationInfo.icon),
        )
    }
}
