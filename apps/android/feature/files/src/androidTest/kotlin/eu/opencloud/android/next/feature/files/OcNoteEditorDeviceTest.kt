package eu.opencloud.android.next.feature.files

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicReference

@RunWith(AndroidJUnit4::class)
class OcNoteEditorDeviceTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test
    fun bundledEditorLoadsAndSnapshotsAnOpenCloudDocument() {
        val note =
            """{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Research note","marks":[{"type":"bold"}]}]}]}"""
        val status = AtomicReference(OcNoteEditorStatus.Loading)
        val controller = OcNoteEditorController()
        compose.setContent {
            OpenCloudTheme {
                OcNoteEditor(
                    document = note,
                    readOnly = false,
                    onDocumentChange = {},
                    onStatusChange = status::set,
                    modifier = Modifier.fillMaxSize(),
                    controller = controller,
                )
            }
        }
        compose.waitUntil(15_000) { status.get() != OcNoteEditorStatus.Loading }
        assertEquals(OcNoteEditorStatus.Ready, status.get())
        compose.onNodeWithContentDescription("Bold").assertIsDisplayed()
        compose.onNodeWithContentDescription("More formatting options").performClick()
        compose.onNodeWithText("Heading").assertIsDisplayed()
        compose.onNodeWithText("Checklist").assertIsDisplayed()
        compose.onNodeWithText("Redo").assertIsDisplayed()
        val snapshot = runBlocking { withContext(Dispatchers.Main) { controller.snapshot() } }
        assertEquals(note, snapshot)
    }
}
