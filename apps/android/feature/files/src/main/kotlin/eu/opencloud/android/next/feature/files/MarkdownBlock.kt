package eu.opencloud.android.next.feature.files

import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withStyle
import org.commonmark.ext.gfm.strikethrough.Strikethrough
import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.BlockQuote
import org.commonmark.node.Code
import org.commonmark.node.Emphasis
import org.commonmark.node.HardLineBreak
import org.commonmark.node.HtmlInline
import org.commonmark.node.Image
import org.commonmark.node.Link
import org.commonmark.node.LinkReferenceDefinition
import org.commonmark.node.ListBlock
import org.commonmark.node.ListItem
import org.commonmark.node.Node
import org.commonmark.node.OrderedList
import org.commonmark.node.Paragraph
import org.commonmark.node.SoftLineBreak
import org.commonmark.node.StrongEmphasis
import org.commonmark.node.Text
import org.commonmark.parser.IncludeSourceSpans
import org.commonmark.parser.Parser

internal data class MarkdownBlock(
    val node: Node?,
    val indent: Int,
    val quoted: Boolean,
    val tight: Boolean,
    val marker: String? = null,
)

private data class MarkdownLayout(
    val indent: Int = 0,
    val quoted: Boolean = false,
    val tight: Boolean = false,
)

private fun markdownParser(tables: Boolean): Parser =
    Parser
        .builder()
        .includeSourceSpans(IncludeSourceSpans.BLOCKS)
        .extensions(
            buildList {
                add(StrikethroughExtension.create())
                // Sparse rows can expand into many empty cells. Bound that work separately from input length.
                if (tables) add(TablesExtension.builder().maxCells(2_048).build())
            },
        ).maxOpenBlockParsers(32)
        .maxInlineNesting(32)
        .build()

private val markdownParserWithTables = markdownParser(tables = true)
private val markdownParserWithoutTables by lazy { markdownParser(tables = false) }

internal fun parseMarkdownBlocks(source: String): List<MarkdownBlock> {
    val document = parseMarkdown(source)
    val tasks = buildMap { collectTaskMarkers(document, source) }
    // Mask known task markers before inline parsing so they cannot consume a reference link.
    val previewDocument =
        if (tasks.isEmpty()) {
            document
        } else {
            val masked = StringBuilder(source)
            for (start in tasks.keys) masked.replace(start, start + 3, TASK_PLACEHOLDER)
            parseMarkdown(masked.toString())
        }
    return buildList {
        addMarkdownBlocks(previewDocument, MarkdownLayout(), tasks)
    }
}

private fun parseMarkdown(source: String): Node =
    try {
        markdownParserWithTables.parse(source)
    } catch (_: IllegalArgumentException) {
        // The tables extension rejects input beyond its cell budget. Keep the remaining syntax readable.
        markdownParserWithoutTables.parse(source)
    }

internal fun Node.markdownChildren(): Sequence<Node> = generateSequence(firstChild) { it.next }

private fun MutableList<MarkdownBlock>.addMarkdownBlocks(
    container: Node,
    layout: MarkdownLayout,
    tasks: Map<Int, Char>,
) {
    for (node in container.markdownChildren()) {
        when (node) {
            is BlockQuote -> addMarkdownBlocks(node, layout.copy(indent = layout.indent + 1, quoted = true), tasks)
            is ListBlock -> addMarkdownList(node, layout, tasks)
            is LinkReferenceDefinition -> Unit
            else -> add(MarkdownBlock(node, layout.indent, layout.quoted, layout.tight))
        }
    }
}

private fun MutableList<MarkdownBlock>.addMarkdownList(
    list: ListBlock,
    layout: MarkdownLayout,
    tasks: Map<Int, Char>,
) {
    val itemLayout = layout.copy(indent = layout.indent + 1, tight = list.isTight)
    val startingNumber = (list as? OrderedList)?.markerStartNumber
    list.markdownChildren().forEachIndexed { index, item ->
        val firstRow = size
        val task = takeTaskMarker(item.firstChild as? Paragraph, tasks)
        val marker = markdownListMarker(task, startingNumber?.plus(index))
        addMarkdownBlocks(item, itemLayout, tasks)
        if (size > firstRow && this[firstRow].indent == itemLayout.indent && this[firstRow].marker == null) {
            this[firstRow] = this[firstRow].copy(marker = marker)
        } else {
            add(firstRow, MarkdownBlock(null, itemLayout.indent, itemLayout.quoted, itemLayout.tight, marker))
        }
    }
}

private fun MutableMap<Int, Char>.collectTaskMarkers(
    container: Node,
    source: String,
) {
    for (node in container.markdownChildren()) {
        when (node) {
            is ListItem -> {
                val start = (node.firstChild as? Paragraph)?.sourceSpans?.firstOrNull()?.inputIndex
                val match = start?.let { taskMarker.matchAt(source, it) }
                if (start != null && match != null) put(start, match.groupValues[1].single())
                collectTaskMarkers(node, source)
            }
            is ListBlock, is BlockQuote -> collectTaskMarkers(node, source)
        }
    }
}

private fun takeTaskMarker(
    paragraph: Paragraph?,
    tasks: Map<Int, Char>,
): Char? {
    val start = paragraph?.sourceSpans?.firstOrNull()?.inputIndex
    val task = start?.let(tasks::get)
    val text = paragraph?.firstChild as? Text
    if (task != null && text != null) {
        text.literal = text.literal.removePrefix(TASK_PLACEHOLDER).trimStart(' ', '\t')
    }
    return task
}

private val taskMarker = Regex("""\[([ xX])][ \t]+""")
private const val TASK_PLACEHOLDER = "\uE000\uE000\uE000"

private fun markdownListMarker(
    task: Char?,
    number: Int?,
): String {
    val numbered = number?.let { "$it." }
    if (task == null) return numbered ?: "•"
    val checkbox = if (task == ' ') "☐" else "☑"
    return numbered?.let { "$it $checkbox" } ?: checkbox
}

internal fun markdownInlineText(container: Node): AnnotatedString =
    buildAnnotatedString {
        appendMarkdownChildren(container)
    }

private fun AnnotatedString.Builder.appendMarkdownChildren(container: Node) {
    for (node in container.markdownChildren()) {
        when (node) {
            is Text -> append(node.literal)
            is Code -> withStyle(SpanStyle(fontFamily = FontFamily.Monospace)) { append(node.literal) }
            is SoftLineBreak -> append(' ')
            is HardLineBreak -> append('\n')
            is HtmlInline -> append(node.literal)
            else -> appendMarkdownContainer(node)
        }
    }
}

private fun AnnotatedString.Builder.appendMarkdownContainer(node: Node) {
    val style =
        when (node) {
            is StrongEmphasis -> SpanStyle(fontWeight = FontWeight.Bold)
            is Emphasis, is Image -> SpanStyle(fontStyle = FontStyle.Italic)
            is Strikethrough -> SpanStyle(textDecoration = TextDecoration.LineThrough)
            is Link -> SpanStyle(textDecoration = TextDecoration.Underline)
            else -> null
        }
    // Only textual label/alt text enters the preview. Destination URLs never enter a span or an action.
    if (style == null) appendMarkdownChildren(node) else withStyle(style) { appendMarkdownChildren(node) }
}
