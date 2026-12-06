package eu.opencloud.android.next

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Process
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import eu.opencloud.android.next.core.sync.TextDraftStore
import eu.opencloud.android.next.core.sync.withCancellableVaultUploadSource
import kotlinx.coroutines.CancellationException
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer

internal data class ExternalOcNoteDocument(
    val name: String,
    val text: String,
)

internal fun externalOcNoteUri(
    packageName: String,
    uri: Uri,
): Boolean {
    if (uri.scheme != ContentResolver.SCHEME_CONTENT || uri.path.isNullOrEmpty()) return false
    val noAuthorityDecorations = uri.userInfo == null && uri.port == -1 && uri.fragment == null
    val authority = uri.authority.orEmpty()
    return noAuthorityDecorations && isExternalNoteAuthority(packageName, authority)
}

private fun isExternalNoteAuthority(
    packageName: String,
    authority: String,
): Boolean = authority.isNotEmpty() && authority != packageName && !authority.startsWith("$packageName.")

internal fun hasOcNoteUriGrant(
    context: Context,
    uri: Uri,
    mode: Int,
): Boolean =
    runCatching { context.checkUriPermission(uri, Process.myPid(), Process.myUid(), mode) }
        .getOrDefault(PackageManager.PERMISSION_DENIED) == PackageManager.PERMISSION_GRANTED

internal fun supportedOcNoteName(
    providerName: String?,
    uriSegment: String?,
): String? =
    (providerName ?: uriSegment)?.takeIf {
        it.length in 8..255 &&
            it.endsWith(".ocnote", ignoreCase = true) &&
            it.none { character -> character == '/' || character == '\\' || Character.isISOControl(character) }
    }

internal suspend fun readExternalOcNote(
    context: Context,
    uri: Uri,
    allowed: () -> Boolean,
): ExternalOcNoteDocument? =
    runCatching {
        check(allowed())
        val resolver = context.contentResolver
        val projection = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val name =
            resolver.query(uri, projection, null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val size = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (size >= 0 && !cursor.isNull(size)) {
                    check(cursor.getLong(size) in 0..TextDraftStore.MAX_TEXT_BYTES.toLong())
                }
                val displayName = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (displayName >= 0) cursor.getString(displayName) else null
            }
        val noteName = requireNotNull(supportedOcNoteName(name, uri.lastPathSegment))
        val mime = resolver.getType(uri)
        check(mime == null || mime in SupportedSourceMimes)
        check(allowed())
        val text = withCancellableVaultUploadSource(context, uri) { source -> readOcNoteText(source, allowed) }
        ExternalOcNoteDocument(noteName, text)
    }.onFailure { if (it is CancellationException) throw it }.getOrNull()

internal fun readOcNoteText(
    source: InputStream,
    allowed: () -> Boolean,
): String {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
    while (true) {
        check(allowed())
        val count = source.read(buffer)
        if (count == -1) break
        if (count == 0 || output.size() + count > TextDraftStore.MAX_TEXT_BYTES) {
            throw IOException("Invalid note size")
        }
        output.write(buffer, 0, count)
    }
    check(allowed())
    return Charsets.UTF_8
        .newDecoder()
        .decode(ByteBuffer.wrap(output.toByteArray()))
        .toString()
}

internal fun canWriteExternalNoteCopy(
    context: Context,
    source: Uri?,
    destination: Uri,
): Boolean {
    if (source == null || !externalOcNoteUri(context.packageName, destination) || source == destination) return false
    val writeGranted = hasOcNoteUriGrant(context, destination, Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
    return writeGranted &&
        DocumentsContract.isDocumentUri(context, destination) &&
        isSeparateDocument(context, source, destination)
}

private fun isSeparateDocument(
    context: Context,
    source: Uri,
    destination: Uri,
): Boolean =
    source.authority != destination.authority ||
        (
            DocumentsContract.isDocumentUri(context, source) &&
                DocumentsContract.getDocumentId(source) != DocumentsContract.getDocumentId(destination)
        )

internal fun writeExternalOcNoteCopy(
    resolver: ContentResolver,
    uri: Uri,
    contents: String,
    allowed: () -> Boolean,
): Boolean =
    runCatching {
        val bytes = contents.toByteArray(Charsets.UTF_8)
        check(bytes.size <= TextDraftStore.MAX_TEXT_BYTES && allowed())
        requireNotNull(resolver.openOutputStream(uri, "w")).use { output ->
            for (offset in bytes.indices step DEFAULT_BUFFER_SIZE) {
                check(allowed())
                output.write(bytes, offset, minOf(DEFAULT_BUFFER_SIZE, bytes.size - offset))
            }
            check(allowed())
        }
        true
    }.getOrDefault(false)

private val SupportedSourceMimes =
    setOf("application/json", "application/octet-stream", "text/plain", "application/x-unknown-content-type")
