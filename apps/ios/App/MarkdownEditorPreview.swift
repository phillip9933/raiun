import Foundation
import SwiftUI

struct MarkdownPreviewBlock {
  enum Kind: Equatable {
    case paragraph
    case heading(Int)
    case code
    case divider
  }

  let content: AttributedString
  let kind: Kind
  let marker: String?
  let indent: Int
  let quoted: Bool

  static func supports(fileName: String) -> Bool {
    let suffix = (fileName as NSString).pathExtension.lowercased()
    return suffix == "md" || suffix == "markdown"
  }

  static func render(_ source: String) -> [Self] {
    guard source.contains(where: { !$0.isWhitespace }) else { return [] }
    let options = AttributedString.MarkdownParsingOptions(
      allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .throwError)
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
    return parsed.runs[\.presentationIntent].map { intent, range in
      let chain = intent?.components ?? []
      // A text block is the innermost component. Normalize the hierarchy before
      // finding the nearest list item and its containing list.
      let components: [PresentationIntent.IntentType]
      switch chain.first?.kind {
      case .paragraph, .header, .codeBlock, .thematicBreak:
        components = Array(chain.reversed())
      default:
        components = chain
      }
      let kind: Kind =
        switch components.last?.kind {
        case .header(let level): .heading(level)
        case .codeBlock: .code
        case .thematicBreak: .divider
        default: .paragraph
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
      return Self(
        content: inertText(parsed[range]), kind: kind, marker: marker,
        indent: listItems.count, quoted: components.contains { $0.kind == .blockQuote })
    }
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
    }
  }
}
