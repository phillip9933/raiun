package eu.opencloud.android.next.feature.files

import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.test.ext.junit.runners.AndroidJUnit4
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class NewFilePickerTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun addMenuOffersThreeFileTypesAndAppendsSelectedExtension() {
        val created = mutableListOf<String>()
        renderAddMenu(created)
        openPicker()
        compose.onAllNodesWithText(string(R.string.browser_new_file_drafts)).assertCountEquals(0)
        compose.onNodeWithText(string(R.string.browser_new_file_text, ".txt")).assertIsDisplayed()
        compose.onNodeWithText(string(R.string.browser_new_file_opencloud_note, ".ocnote")).assertIsDisplayed()
        selectMarkdown()

        compose.onNode(hasSetTextAction()).performTextReplacement("Meeting notes")
        compose.onNodeWithText(string(R.string.browser_create)).performClick()
        compose.runOnIdle { assertEquals(listOf("Meeting notes.md"), created) }
    }

    @Test fun createRejectsInvalidNamesAndKeepsAnExistingMarkdownSuffix() {
        val created = mutableListOf<String>()
        renderAddMenu(created)
        openPicker()
        selectMarkdown()

        val name = compose.onNode(hasSetTextAction())
        val create = compose.onNodeWithText(string(R.string.browser_create))
        name.performTextReplacement("folder/notes")
        create.assertIsNotEnabled()
        compose.onNodeWithText(string(R.string.browser_new_file_invalid_name)).assertIsDisplayed()
        name.performTextReplacement(".md")
        create.assertIsNotEnabled()
        name.performTextReplacement("notes.MD")
        create.performClick()
        compose.runOnIdle { assertEquals(listOf("notes.MD"), created) }
    }

    private fun renderAddMenu(created: MutableList<String>) {
        compose.setContent {
            OpenCloudTheme {
                var expanded by remember { mutableStateOf(false) }
                var pickingType by remember { mutableStateOf(false) }
                var type by remember { mutableStateOf<NewFileType?>(null) }

                FileBrowserAddMenu(
                    expanded = expanded,
                    destination = "Personal",
                    onExpand = { expanded = it },
                    actions =
                        FileBrowserAddActions(
                            onDestination = {},
                            onUpload = {},
                            onScan = {},
                            onNewFolder = {},
                            onNewSpace = {},
                            onNewFile = { pickingType = true },
                        ),
                )
                if (pickingType) {
                    NewFilePicker(
                        onSelect = {
                            pickingType = false
                            type = it
                        },
                        onDismiss = { pickingType = false },
                    )
                }
                type?.let { selected ->
                    NewFileNameDialog(
                        type = selected,
                        onDismiss = { type = null },
                        onConfirm = {
                            created += it
                            type = null
                        },
                    )
                }
            }
        }
    }

    private fun openPicker() {
        compose.onNodeWithContentDescription(string(R.string.browser_new)).performClick()
        val newFile = string(R.string.browser_new_file)
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText(newFile).fetchSemanticsNodes(atLeastOneRootRequired = false).isNotEmpty()
        }
        compose.onNodeWithText(newFile).performClick()
    }

    private fun selectMarkdown() {
        compose.onNodeWithText(string(R.string.browser_new_file_markdown, ".md")).performClick()
    }

    private fun string(
        resource: Int,
        vararg arguments: Any,
    ): String = compose.activity.getString(resource, *arguments)
}
