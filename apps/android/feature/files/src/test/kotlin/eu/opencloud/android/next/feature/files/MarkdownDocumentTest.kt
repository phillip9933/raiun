package eu.opencloud.android.next.feature.files

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.ext.gfm.tables.TableRow
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.HtmlBlock
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.ThematicBreak
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MarkdownDocumentTest {
    @Test
    fun rendersNestedListsWithTheOriginalOrderedStartAndTaskState() {
        val blocks =
            parseMarkdownBlocks(
                """
                4. First
                   - [ ] Pending
                   - [x] Complete
                1. Second

                > Quoted paragraph
                >
                > > 7. Nested quote with a list
                """.trimIndent(),
            )

        assertEquals(listOf("4.", "☐", "☑", "5.", null, "7."), blocks.map { it.marker })
        assertEquals(listOf(1, 2, 2, 1, 1, 3), blocks.map { it.indent })
        assertEquals(listOf(false, false, false, false, true, true), blocks.map { it.quoted })
        assertEquals(
            listOf("First", "Pending", "Complete", "Second", "Quoted paragraph", "Nested quote with a list"),
            blocks.map { markdownInlineText(requireNotNull(it.node)).text },
        )
    }

    @Test
    fun escapedTaskSyntaxStaysLiteralAndARealMarkerLeavesReferencesIntact() {
        val source =
            """
            - \[x] Literal
            - &#91;x] Encoded
            - [x] [linked]
            - [ ] **Pending**

            [x]: https://example.invalid/marker
            [linked]: https://example.invalid/link
            """.trimIndent()
        val blocks = parseMarkdownBlocks(source)

        assertEquals(listOf("•", "•", "☑", "☐"), blocks.map { it.marker })
        assertEquals(
            listOf("[x] Literal", "[x] Encoded", "linked", "Pending"),
            blocks.map { markdownInlineText(requireNotNull(it.node)).text },
        )
    }

    @Test
    fun distinguishesHeadingsParagraphBreaksAndLiteralCode() {
        val blocks =
            parseMarkdownBlocks(
                """
                Main title
                ==========

                ### Other title ###

                This wraps
                normally.\
                Here is a hard break.

                ~~~kotlin
                  val literal = "*untouched*"
                ~~~

                    ![not an image](literal)

                ---
                """.trimIndent(),
            )

        val nodes = blocks.map { it.node }
        assertEquals(listOf(1, 3), nodes.filterIsInstance<Heading>().map { it.level })
        assertEquals("Other title", markdownInlineText(requireNotNull(nodes[1])).text)
        assertEquals("This wraps normally.\nHere is a hard break.", markdownInlineText(requireNotNull(nodes[2])).text)
        assertEquals("  val literal = \"*untouched*\"\n", (nodes[3] as FencedCodeBlock).literal)
        assertEquals("![not an image](literal)\n", (nodes[4] as IndentedCodeBlock).literal)
        assertTrue(nodes[5] is ThematicBreak)
    }

    @Test
    fun appliesNestedInlineStylesAndUsesOnlyLabelsForLinksAndImages() {
        val block =
            parseMarkdownBlocks(
                """
                _**both**_ ~~gone~~ ``a`b`` \*literal\* &amp; [reference][id]
                ![image alt](https://example.invalid/image) <b>literal HTML</b>

                [id]: https://example.invalid/link
                """.trimIndent(),
            ).single()
        val rendered = markdownInlineText(requireNotNull(block.node))

        assertEquals("both gone a`b *literal* & reference image alt <b>literal HTML</b>", rendered.text)
        assertTrue(rendered.spanStyles.any { it.start == 0 && it.end == 4 && it.item.fontWeight == FontWeight.Bold })
        assertTrue(rendered.spanStyles.any { it.start == 0 && it.end == 4 && it.item.fontStyle == FontStyle.Italic })
        assertTrue(rendered.spanStyles.any { it.item.textDecoration == TextDecoration.LineThrough })
        assertTrue(rendered.spanStyles.any { it.item.textDecoration == TextDecoration.Underline })
        assertTrue(rendered.spanStyles.any { it.item.fontFamily == FontFamily.Monospace })
        assertTrue(rendered.getStringAnnotations(0, rendered.length).isEmpty())
    }

    @Test
    fun tableKeepsAlignmentEscapedPipesAndInlineFormatting() {
        val table =
            parseMarkdownBlocks(
                """
                Name | Size | State
                :--- | ---: | :---:
                a\|b | **2 GB** | `queued`
                """.trimIndent(),
            ).single().node as TableBlock
        val cells =
            table
                .markdownChildren()
                .flatMap { it.markdownChildren().filterIsInstance<TableRow>() }
                .map { it.markdownChildren().filterIsInstance<TableCell>().toList() }
                .toList()

        assertEquals(listOf("Name", "Size", "State"), cells.first().map { markdownInlineText(it).text })
        assertEquals(listOf("a|b", "2 GB", "queued"), cells.last().map { markdownInlineText(it).text })
        assertEquals(
            listOf(TableCell.Alignment.LEFT, TableCell.Alignment.RIGHT, TableCell.Alignment.CENTER),
            cells.last().map { it.alignment },
        )
        assertTrue(cells.first().all { it.isHeader })
        assertTrue(markdownInlineText(cells.last()[1]).spanStyles.any { it.item.fontWeight == FontWeight.Bold })
    }

    @Test
    fun preservesRawHtmlAsLiteralTextAndHandlesExcessiveNesting() {
        val html = "<script>example()</script>"
        assertEquals(html, (parseMarkdownBlocks(html).single().node as HtmlBlock).literal)
        val quote = "> ".repeat(1000) + "quoted"
        val link = "[".repeat(1000) + "label" + "](https://example.invalid)".repeat(1000)
        val nested = "$quote\n\n$link"
        val blocks = parseMarkdownBlocks(nested)
        assertTrue(blocks.size >= 2)
        assertTrue(blocks.all { it.indent <= 32 })
        assertTrue(blocks.any { markdownInlineText(requireNotNull(it.node)).text.contains("label") })
    }

    @Test
    fun oversizedSparseTablesFallBackToTextWithoutLosingTheFollowingHeading() {
        val columns = 50
        val heading = List(columns) { "Column" }.joinToString(" | ")
        val separator = List(columns) { "---" }.joinToString(" | ")
        val rows = List(50) { "value | next" }.joinToString("\n")
        val blocks = parseMarkdownBlocks("$heading\n$separator\n$rows\n\n# After table")

        assertTrue(blocks.none { it.node is TableBlock })
        assertEquals("After table", markdownInlineText(blocks.last().node as Heading).text)
    }
}
