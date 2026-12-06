package eu.opencloud.android.next.feature.files

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withStyle
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudDimensions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.ext.gfm.tables.TableRow
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.HtmlBlock
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Node
import org.commonmark.node.ThematicBreak

@Composable
internal fun MarkdownPreview(
    source: String,
    modifier: Modifier = Modifier,
) {
    val blocks by produceState<List<MarkdownBlock>?>(null, source) {
        value = withContext(Dispatchers.Default) { previewBlocks(source) }
    }
    val parsed = blocks
    when {
        parsed == null -> Box(modifier, contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        parsed.isEmpty() -> Text(stringResource(R.string.markdown_preview_empty), modifier = modifier)
        else -> {
            LazyColumn(modifier) {
                items(parsed) { block ->
                    SelectionContainer {
                        MarkdownBlockContent(block)
                    }
                }
            }
        }
    }
}

private fun previewBlocks(source: String): List<MarkdownBlock> =
    buildList {
        for (block in parseMarkdownBlocks(source)) {
            val table = block.node as? TableBlock
            if (table == null) {
                add(block)
            } else {
                val rows = table.markdownTableRows().toList()
                val columns = rows.firstOrNull()?.markdownChildren()?.count() ?: 0
                if (rows.size <= 80 && columns in 1..16) {
                    add(block)
                } else {
                    for ((index, row) in rows.withIndex()) {
                        add(block.copy(node = row, marker = block.marker.takeIf { index == 0 }, tight = true))
                    }
                }
            }
        }
    }

@Composable
private fun MarkdownBlockContent(block: MarkdownBlock) {
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(
                    start = OpenCloudDimensions.SpacingSm * block.indent.coerceAtMost(5),
                    bottom = if (block.tight) OpenCloudDimensions.SpacingXs else OpenCloudDimensions.SpacingSm,
                ),
        horizontalArrangement = Arrangement.spacedBy(OpenCloudDimensions.SpacingXs),
    ) {
        block.marker?.let { Text(it) }
        Column(
            modifier =
                Modifier.weight(1f).then(
                    if (block.quoted) {
                        Modifier
                            .background(MaterialTheme.colorScheme.surfaceContainer)
                            .padding(horizontal = OpenCloudDimensions.SpacingXs)
                    } else {
                        Modifier
                    },
                ),
        ) {
            block.node?.let { MarkdownNodeContent(it) }
        }
    }
}

@Composable
private fun MarkdownNodeContent(node: Node) {
    when (node) {
        is Heading ->
            Text(
                text = markdownInlineText(node),
                style = markdownHeadingStyle(node.level),
                modifier = Modifier.semantics { heading() },
            )
        is FencedCodeBlock -> MarkdownLiteral(node.literal)
        is IndentedCodeBlock -> MarkdownLiteral(node.literal)
        is HtmlBlock -> MarkdownLiteral(node.literal)
        is ThematicBreak -> HorizontalDivider(Modifier.padding(vertical = OpenCloudDimensions.SpacingXs))
        is TableBlock -> MarkdownTable(node)
        is TableRow -> MarkdownWideTableRow(node)
        else -> Text(markdownInlineText(node), style = MaterialTheme.typography.bodyLarge)
    }
}

@Composable
private fun markdownHeadingStyle(level: Int) =
    with(MaterialTheme.typography) {
        when (level) {
            1 -> headlineSmall
            2 -> titleMedium
            3 -> bodyMedium.copy(fontWeight = FontWeight.Bold)
            else -> bodySmall.copy(fontWeight = FontWeight.Bold)
        }
    }

@Composable
private fun MarkdownLiteral(literal: String) {
    Text(
        text = literal.removeSuffix("\n"),
        style = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
        modifier =
            Modifier
                .fillMaxWidth()
                .background(MaterialTheme.colorScheme.surfaceContainer)
                .padding(OpenCloudDimensions.SpacingSm),
    )
}

private fun TableBlock.markdownTableRows(): Sequence<TableRow> =
    markdownChildren().flatMap { section -> section.markdownChildren().filterIsInstance<TableRow>() }

@Composable
private fun MarkdownTable(table: TableBlock) {
    Column(Modifier.horizontalScroll(rememberScrollState())) {
        for (row in table.markdownTableRows()) {
            Row(Modifier.height(IntrinsicSize.Min)) {
                for (cell in row.markdownChildren().filterIsInstance<TableCell>()) {
                    MarkdownTableCell(cell)
                }
            }
        }
    }
}

@Composable
private fun MarkdownTableCell(cell: TableCell) {
    val weight = if (cell.isHeader) FontWeight.Bold else FontWeight.Normal
    val alignment =
        when (cell.alignment) {
            TableCell.Alignment.CENTER -> TextAlign.Center
            TableCell.Alignment.RIGHT -> TextAlign.Right
            else -> TextAlign.Left
        }
    Text(
        text = markdownInlineText(cell),
        textAlign = alignment,
        fontWeight = weight,
        modifier =
            Modifier
                .width(OpenCloudDimensions.MarkdownTableCellWidth)
                .fillMaxHeight()
                .border(OpenCloudDimensions.DividerThickness, MaterialTheme.colorScheme.outlineVariant)
                .padding(OpenCloudDimensions.SpacingSm),
    )
}

@Composable
private fun MarkdownWideTableRow(row: TableRow) {
    val text =
        buildAnnotatedString {
            row.markdownChildren().filterIsInstance<TableCell>().forEachIndexed { index, cell ->
                if (index > 0) append(" | ")
                val weight = if (cell.isHeader) FontWeight.Bold else FontWeight.Normal
                withStyle(SpanStyle(fontWeight = weight)) { append(markdownInlineText(cell)) }
            }
        }
    Text(text, style = MaterialTheme.typography.bodyLarge)
}
