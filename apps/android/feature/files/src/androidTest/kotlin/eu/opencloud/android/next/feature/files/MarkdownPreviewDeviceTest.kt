package eu.opencloud.android.next.feature.files

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class MarkdownPreviewDeviceTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun showsFormattedBlocksAndReturnsToExactSource() {
        val source =
            """
            # Trip notes

            - [x] **Tickets**

            | Day | Plan |
            | --- | ---- |
            | Mon | Walk |

            [Map label](https://example.invalid/map)
            """.trimIndent()
        compose.setContent {
            OpenCloudTheme {
                MarkdownEditor(source, {}, enabled = true, modifier = Modifier.fillMaxSize())
            }
        }
        compose.onNodeWithText("Preview").performClick()
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText("Trip notes").fetchSemanticsNodes(atLeastOneRootRequired = false).isNotEmpty()
        }
        compose.onNodeWithText("Trip notes").assertIsDisplayed()
        compose.onNodeWithText("☑").assertIsDisplayed()
        compose.onNodeWithText("Tickets").assertIsDisplayed()
        compose.onNodeWithText("Walk").assertIsDisplayed()
        compose.onNodeWithText("Map label").assertIsDisplayed()
        compose.onNodeWithText("https://example.invalid/map").assertDoesNotExist()
        compose.onNodeWithText("Edit").performClick()
        compose.onNodeWithText(source).assertIsDisplayed()
    }
}
