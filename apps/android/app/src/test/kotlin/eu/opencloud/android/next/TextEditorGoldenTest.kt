package eu.opencloud.android.next

import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import com.github.takahirom.roborazzi.captureRoboImage
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import eu.opencloud.android.next.core.sync.TextDraft
import eu.opencloud.android.next.feature.files.TextEditorScreen
import eu.opencloud.android.next.feature.files.TextEditorState
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w360dp-h800dp")
class TextEditorGoldenTest {
    @get:Rule val composeRule = createAndroidComposeRule<ComponentActivity>()
    private val draft =
        TextDraft(
            "account",
            "space",
            "notes",
            "/Notes.txt",
            "Notes.txt",
            "text/plain",
            "\"v1\"",
            "Meeting notes\n\nKeep the original photos.\nReview the upload history.\n",
        )

    @Test fun editableDraft_matchesGoldenAndSavesOnlyWhenRequested() {
        var saves = 0
        composeRule.activity.setContent {
            OpenCloudTheme {
                TextEditorScreen(TextEditorState(draft, busy = false), {}, { saves++ }, {}, {}, onSaveAs = {})
            }
        }
        assertEquals(0, saves)
        composeRule.onNodeWithText("Save").performClick()
        assertEquals(1, saves)
        composeRule.onRoot().captureRoboImage("src/test/snapshots/images/text_editor.png")
    }

    @Test fun queuedDraft_disablesDuplicateSubmission() {
        composeRule.activity.setContent {
            OpenCloudTheme(darkTheme = true) {
                TextEditorScreen(TextEditorState(draft.copy(queuedId = "upload"), busy = false), {}, {}, {}, {})
            }
        }
        composeRule.onNodeWithText("Save").assertIsNotEnabled()
        composeRule.onNodeWithText("Discard draft").assertDoesNotExist()
        composeRule.onRoot().captureRoboImage("src/test/snapshots/images/text_editor_queued_dark.png")
    }

    @Test fun bothBackControlsProtectDraftAndOfferSaveOrDiscard() {
        var closed = 0
        var discarded = 0
        var saved = 0
        composeRule.activity.setContent {
            OpenCloudTheme {
                TextEditorScreen(
                    TextEditorState(draft.copy(hasPendingEdits = true), busy = false),
                    {},
                    {},
                    {},
                    { closed++ },
                    onDiscard = { discarded++ },
                    onSaveAndClose = { saved++ },
                )
            }
        }
        composeRule.onNodeWithContentDescription("Back").performClick()
        composeRule.onNodeWithText("Save changes?").assertExists()
        assertEquals(0, closed)
        assertEquals(0, discarded)
        composeRule.onNodeWithText("Keep editing").performClick()
        composeRule.onNodeWithText("Save changes?").assertDoesNotExist()
        composeRule.runOnUiThread { composeRule.activity.onBackPressedDispatcher.onBackPressed() }
        composeRule.onNode(hasText("Save") and hasAnyAncestor(isDialog())).performClick()
        assertEquals(1, saved)
        assertEquals(0, discarded)
        composeRule.onNodeWithContentDescription("Back").performClick()
        composeRule.onNodeWithText("Discard").performClick()
        assertEquals(1, discarded)
    }

    @Test fun unchangedFileClosesWithoutConfirmation() {
        var closed = 0
        composeRule.activity.setContent {
            OpenCloudTheme {
                TextEditorScreen(TextEditorState(draft, busy = false), {}, {}, {}, { closed++ })
            }
        }
        composeRule.onNodeWithContentDescription("Back").performClick()
        assertEquals(1, closed)
        composeRule.onNodeWithText("Save changes?").assertDoesNotExist()
    }

    @Test fun newDraftHasSaveAsAndNoRenameAction() {
        composeRule.activity.setContent {
            OpenCloudTheme {
                TextEditorScreen(TextEditorState(draft, busy = false, newFile = true), {}, {}, {}, {}, onSaveAs = {})
            }
        }
        composeRule.onNodeWithText("Save as").assertExists()
        composeRule.onNodeWithText("Rename").assertDoesNotExist()
    }
}
