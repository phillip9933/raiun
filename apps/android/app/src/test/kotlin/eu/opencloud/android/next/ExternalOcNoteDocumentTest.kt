package eu.opencloud.android.next

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import eu.opencloud.android.next.core.sync.TextDraftStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.IOException
import java.nio.charset.CharacterCodingException

@RunWith(RobolectricTestRunner::class)
@Config(application = android.app.Application::class, sdk = [31, 35])
class ExternalOcNoteDocumentTest {
    @Test
    fun opaqueUriIsAcceptedAfterDisplayNameValidation() {
        assertEquals("Trip plan.ocnote", supportedOcNoteName("Trip plan.ocnote", "6cbb31ba"))
        assertEquals("weekly.ocnote", supportedOcNoteName(null, "weekly.ocnote"))
        assertNull(supportedOcNoteName("regular.json", "cloaked.ocnote"))
        assertNull(supportedOcNoteName("../notes.ocnote", "document"))
    }

    @Test
    fun ownCrossProfileFileAndNetworkUrisAreRefused() {
        val packageName = "app.raiun.cloud"
        assertTrue(externalOcNoteUri(packageName, Uri.parse("content://com.example.files/document/abc")))
        assertFalse(externalOcNoteUri(packageName, Uri.parse("content://app.raiun.cloud.documents/document/abc")))
        assertFalse(externalOcNoteUri(packageName, Uri.parse("content://app.raiun.cloud.vault-export/document/abc")))
        assertFalse(externalOcNoteUri(packageName, Uri.parse("content://10@com.example.files/document/abc")))
        assertFalse(externalOcNoteUri(packageName, Uri.parse("file:///storage/example.ocnote")))
        assertFalse(externalOcNoteUri(packageName, Uri.parse("https://example.org/notes.ocnote")))
    }

    @Test
    fun manifestResolvesOnlySuffixedContentPaths() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()

        fun matches(uri: String): Boolean =
            context.packageManager
                .queryIntentActivities(
                    Intent(
                        Intent.ACTION_VIEW,
                    ).setDataAndType(Uri.parse(uri), "application/octet-stream").setPackage(context.packageName),
                    PackageManager.MATCH_DEFAULT_ONLY,
                ).any { it.activityInfo.name == OpenCloudNoteActivity::class.java.name }

        assertTrue(matches("content://example.files/Meeting.ocnote"))
        assertFalse(matches("content://example.files/Meeting.json"))
        assertFalse(matches("content://example.files/document/183"))
        assertFalse(matches("https://example.files/Meeting.ocnote"))
    }

    @Test
    fun payloadMustBeValidUtf8WithinEditorLimit() {
        val fixture = """{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"旅"}]}]}"""
        assertEquals(fixture, readOcNoteText(fixture.byteInputStream()) { true })
        assertThrows(CharacterCodingException::class.java) {
            readOcNoteText(byteArrayOf(0xc3.toByte()).inputStream()) { true }
        }
        assertThrows(IOException::class.java) {
            readOcNoteText(ByteArray(TextDraftStore.MAX_TEXT_BYTES + 1).inputStream()) { true }
        }
        assertThrows(IllegalStateException::class.java) {
            readOcNoteText(fixture.byteInputStream()) { false }
        }
    }
}
