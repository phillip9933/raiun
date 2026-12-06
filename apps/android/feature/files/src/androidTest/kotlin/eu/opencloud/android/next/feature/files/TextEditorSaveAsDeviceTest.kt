package eu.opencloud.android.next.feature.files

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.test.ext.junit.runners.AndroidJUnit4
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import eu.opencloud.android.next.core.sync.TextDraft
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class TextEditorSaveAsDeviceTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun saveAsKeepsTheExtensionAndNeverInvokesSaveOnTheOriginal() {
        val draft =
            TextDraft(
                accountId = "account",
                spaceId = "space",
                resourceId = "id",
                path = "/Notes.txt",
                name = "Notes.txt",
                mimeType = "text/plain",
                baseETag = "\"v1\"",
                text = "Edited text",
            )
        var originalSaves = 0
        var copy: String? = null
        compose.setContent {
            OpenCloudTheme {
                TextEditorScreen(
                    TextEditorState(draft, busy = false),
                    {},
                    { originalSaves++ },
                    {},
                    {},
                    onSaveAs = { copy = it },
                )
            }
        }
        compose.onNodeWithText("Save as").performClick()
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText("Name").fetchSemanticsNodes(atLeastOneRootRequired = false).isNotEmpty()
        }
        val name = compose.onNode(hasSetTextAction() and hasAnyAncestor(isDialog()))
        val saveCopy = compose.onNode(hasText("Save") and hasAnyAncestor(isDialog()))
        name.performTextReplacement("notes.TXT")
        saveCopy.assertIsNotEnabled()
        name.performTextReplacement("Notes for review")
        saveCopy.performClick()
        compose.runOnIdle {
            assertEquals("Notes for review.txt", copy)
            assertEquals(0, originalSaves)
        }
    }
}
