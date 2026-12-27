import Foundation
import SwiftUI

struct MarkdownPreviewBlock {
  enum Kind: Equatable {
    case paragraph
    case heading(Int)
    case code
    case divider
    case table(Table)
  }

  struct Table: Equatable {
    struct Row: Equatable {
      let identity: Int
      let isHeader: Bool
      var cells: [Int: AttributedString] = [:]
    }

    let columns: [PresentationIntent.TableColumn]
    var rows: [Row] = []

    var fitsGrid: Bool {
      // Keep the eager grid bounded. Larger tables remain readable as wrapping rows.
      columns.count <= 16 && rows.count <= 80
    }

    mutating func append(
      _ content: AttributedString, row: PresentationIntent.IntentType, column: Int
    ) {
      if rows.last?.identity != row.identity {
        rows.append(Row(identity: row.identity, isHeader: row.kind == .tableHeaderRow))
      }
      rows[rows.count - 1].cells[column, default: AttributedString()] += content
    }

    func heading(for column: Int) -> AttributedString? {
      guard let header = rows.first, header.isHeader else { return nil }
      return header.cells[column]
    }
  }

  let content: AttributedString
  let kind: Kind
  let marker: String?
  let indent: Int
  let quoted: Bool
  var sourceLine: Int? = nil

  static func supports(fileName: String) -> Bool {
    let suffix = (fileName as NSString).pathExtension.lowercased()
    return suffix == "md" || suffix == "markdown"
  }

  static func render(_ source: String) -> [Self] {
    guard source.contains(where: { !$0.isWhitespace }) else { return [] }
    let options = AttributedString.MarkdownParsingOptions(
      allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .throwError,
      appliesSourcePositionAttributes: true)
    guard let parsed = try? AttributedString(markdown: source, options: options),
      !parsed.characters.isEmpty
    else {
      return [
        Self(
          content: AttributedString(source), kind: .paragraph, marker: nil, indent: 0,
          quoted: false)
      ]
    }

    var markedListItems: Set<Int> = []
    var blocks: [Self] = []
    var table: Table?
    var tableIdentity: Int?
    var tableLine: Int?
    var tableLayout: (marker: String?, indent: Int, quoted: Bool) = (nil, 0, false)

    func finishTable() {
      guard let table else { return }
      blocks.append(
        Self(
          content: AttributedString(), kind: .table(table), marker: tableLayout.marker,
          indent: tableLayout.indent, quoted: tableLayout.quoted, sourceLine: tableLine))
    }

    for (intent, range) in parsed.runs[\.presentationIntent] {
      let chain = intent?.components ?? []
      // A text block is the innermost component. Normalize the hierarchy before
      // finding the nearest list item and its containing list.
      let components: [PresentationIntent.IntentType]
      switch chain.first?.kind {
      case .paragraph, .header, .codeBlock, .thematicBreak, .tableCell:
        components = Array(chain.reversed())
      default:
        components = chain
      }
      let listItems = components.indices.filter {
        if case .listItem = components[$0].kind { return true }
        return false
      }
      var marker: String?
      if let index = listItems.last, case .listItem(let ordinal) = components[index].kind,
        markedListItems.insert(components[index].identity).inserted
      {
        marker = components[..<index].last?.kind == .orderedList ? "\(ordinal)." : "•"
      }
      let quoted = components.contains { $0.kind == .blockQuote }
      let sourceLine = parsed[range].runs.first?.markdownSourcePosition?.startLine
      let content = inertText(parsed[range])
      if let cell = components.last, case .tableCell(let column) = cell.kind,
        let row = components.dropLast().last,
        let tableIntent = components.dropLast(2).last,
        case .table(let columns) = tableIntent.kind, columns.indices.contains(column)
      {
        if tableIdentity != tableIntent.identity {
          finishTable()
          table = Table(columns: columns)
          tableIdentity = tableIntent.identity
          tableLine = sourceLine
          tableLayout = (marker, listItems.count, quoted)
        }
        table?.append(content, row: row, column: column)
        continue
      }

      finishTable()
      table = nil
      tableIdentity = nil
      let kind: Kind =
        switch components.last?.kind {
        case .header(let level): .heading(level)
        case .codeBlock: .code
        case .thematicBreak: .divider
        default: .paragraph
        }
      blocks.append(
        Self(
          content: content, kind: kind, marker: marker, indent: listItems.count, quoted: quoted,
          sourceLine: sourceLine))
    }
    finishTable()
    return blocks
  }

  private static func inertText(_ block: AttributedSubstring) -> AttributedString {
    // Rebuild each run. Link, image, HTML and extended attributes never reach the view.
    let allowed: InlinePresentationIntent = [
      .emphasized, .stronglyEmphasized, .code, .strikethrough,
    ]
    var content = AttributedString()
    for run in block.runs {
      var text = AttributedString(String(block[run.range].characters))
      if let intent = run.inlinePresentationIntent {
        let style = intent.intersection(allowed)
        if !style.isEmpty { text.inlinePresentationIntent = style }
      }
      content += text
    }
    return content
  }
}

struct MarkdownEditorPreview: View {
  let blocks: [MarkdownPreviewBlock]

  var body: some View {
    Group {
      if blocks.isEmpty {
        Text("The Markdown document is empty.")
      } else {
        ForEach(blocks.indices, id: \.self) { index in
          let block = blocks[index]
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let marker = block.marker { Text(verbatim: marker) }
            blockText(block)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .padding(.leading, CGFloat(min(block.indent, 3)) * 8 + (block.quoted ? 8 : 0))
          .id(index)
        }
      }
    }
    .environment(\.openURL, OpenURLAction { _ in .discarded })
  }

  @ViewBuilder
  private func blockText(_ block: MarkdownPreviewBlock) -> some View {
    switch block.kind {
    case .heading(let level):
      Text(block.content)
        .font(level == 1 ? .title2.bold() : .headline)
        .accessibilityAddTraits(.isHeader)
    case .code:
      Text(block.content).font(.system(.body, design: .monospaced))
    case .divider:
      Divider().accessibilityHidden(true)
    case .paragraph:
      Text(block.content)
    case .table(let table):
      MarkdownPreviewTable(table: table)
    }
  }
}

private struct MarkdownPreviewTable: View {
  let table: MarkdownPreviewBlock.Table

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @ScaledMetric(relativeTo: .body) private var columnWidth: CGFloat = 144

  var body: some View {
    if table.fitsGrid && !dynamicTypeSize.isAccessibilitySize {
      ScrollView(.horizontal) {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(table.rows.indices, id: \.self) { index in
            let row = table.rows[index]
            HStack(alignment: .top, spacing: 0) {
              ForEach(table.columns.indices, id: \.self) { column in
                let (alignment, textAlignment) = cellAlignment(for: column)
                cellText(row, column: column)
                  .multilineTextAlignment(textAlignment)
                  .fixedSize(horizontal: false, vertical: true)
                  .padding(8)
                  .frame(width: columnWidth, alignment: alignment)
              }
            }
            .background(row.isHeader ? Color.secondary.opacity(0.12) : Color.clear)
            Divider().accessibilityHidden(true)
          }
        }
        .fixedSize(horizontal: true, vertical: false)
      }
    } else {
      LazyVStack(alignment: .leading, spacing: 8) {
        ForEach(table.rows.indices, id: \.self) { index in
          let row = table.rows[index]
          ForEach(row.cells.keys.sorted(), id: \.self) { column in
            if row.isHeader {
              cellText(row, column: column)
            } else {
              VStack(alignment: .leading, spacing: 2) {
                if let heading = table.heading(for: column), !heading.characters.isEmpty {
                  Text(heading).font(.body.bold())
                } else {
                  Text(verbatim: "\(column + 1).").font(.body.bold())
                }
                cellText(row, column: column)
              }
              .accessibilityElement(children: .combine)
            }
          }
          Divider().accessibilityHidden(true)
        }
      }
    }
  }

  private func cellText(_ row: MarkdownPreviewBlock.Table.Row, column: Int) -> some View {
    Text(row.cells[column] ?? AttributedString())
      .font(row.isHeader ? .body.bold() : .body)
      .accessibilityAddTraits(row.isHeader ? .isHeader : [])
  }

  private func cellAlignment(for column: Int) -> (Alignment, TextAlignment) {
    switch table.columns[column].alignment {
    case .center: (.center, .center)
    case .right: (.trailing, .trailing)
    default: (.leading, .leading)
    }
  }
}
