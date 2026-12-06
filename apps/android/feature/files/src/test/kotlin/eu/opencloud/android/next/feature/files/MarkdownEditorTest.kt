package eu.opencloud.android.next.feature.files

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertHasNoClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MarkdownEditorTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun previewShowsEditedMarkdownAndLeavingItKeepsTheExactSource() {
        var source by mutableStateOf("# Old title")
        compose.setContent {
            OpenCloudTheme {
                MarkdownEditor(source, { source = it }, enabled = true, modifier = Modifier.fillMaxSize())
            }
        }

        val edited = "# Review\n- **Important**\n```kotlin\n  val count = 2\n```\n"
        compose.onNodeWithText("Markdown source").performTextReplacement(edited)
        compose.onNodeWithText("Preview").performClick()
        waitForText("Review")
        compose.onNodeWithText("•").assertExists()
        compose.onNodeWithText("Important").assertExists()
        compose.onNodeWithText("  val count = 2").assertExists()
        compose.onNodeWithText("Edit").performClick()

        compose.onNodeWithText(edited).assertExists()
        assertEquals(edited, source)
    }

    @Test fun previewDoesNotMakeDocumentLinksOrImagesInteractive() {
        val link = "[Call](intent://example)"
        val image = "![Tracking image](https://example.invalid/image.png)"
        val html = "<a href=\"https://example.invalid\">Untrusted HTML</a>"
        compose.setContent {
            OpenCloudTheme {
                MarkdownEditor(
                    value = listOf(link, image, html).joinToString("\n\n"),
                    onValueChange = { error("Preview must keep the document unchanged") },
                    enabled = false,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }

        compose.onNodeWithText("Preview").performClick()
        waitForText("Call")
        compose.onNodeWithText("Call").assertHasNoClickAction()
        compose.onNodeWithText("Tracking image").assertHasNoClickAction()
        compose.onNodeWithText(html).assertHasNoClickAction()
    }

    @Test fun previewRendersHeadingTasksAndTableAsNativeContent() {
        val source =
            """
            Review
            ======

            3. Item
               - [x] Done

            Name | Count
            --- | ---:
            Files | **2**
            """.trimIndent()
        compose.setContent {
            OpenCloudTheme {
                MarkdownEditor(
                    value = source,
                    onValueChange = { error("Preview must keep the document unchanged") },
                    enabled = false,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }

        compose.onNodeWithText("Preview").performClick()
        waitForText("Review")
        compose.onNode(hasText("Review") and SemanticsMatcher.keyIsDefined(SemanticsProperties.Heading)).assertExists()
        compose.onNodeWithText("3.").assertExists()
        compose.onNodeWithText("☑").assertHasNoClickAction()
        compose.onNodeWithText("Done").assertExists()
        compose.onNodeWithText("Name").assertExists()
        compose.onNodeWithText("2").assertExists()
    }

    private fun waitForText(text: String) {
        compose.waitUntil(5_000) { compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty() }
    }
}
