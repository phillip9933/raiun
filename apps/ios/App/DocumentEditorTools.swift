import Foundation

/// Source edits use character offsets so a toolbar never splits an emoji or a combining sequence.
enum DocumentSourceEdit: String, CaseIterable {
  case bold, italic, heading, bullet, link, code

  struct Result {
    let text: String
    let selection: Range<Int>
  }

  func apply(to text: String, selection: Range<Int>) -> Result? {
    guard selection.lowerBound >= 0, selection.upperBound <= text.count else { return nil }
    let start = text.index(text.startIndex, offsetBy: selection.lowerBound)
    let end = text.index(text.startIndex, offsetBy: selection.upperBound)
    let selected = String(text[start..<end])
    func replace(
      _ lower: String.Index, _ upper: String.Index, _ value: String,
      _ selection: Range<Int>
    ) -> Result {
      let offset = text.distance(from: text.startIndex, to: lower)
      let edited = String(text[..<lower]) + value + String(text[upper...])
      let length = edited.count
      return Result(
        text: edited,
        selection: min(
          length, offset + selection.lowerBound)..<min(
            length, offset + selection.upperBound))
    }
    switch self {
    case .bold, .italic:
      let marker = self == .bold ? "**" : "*"
      let leading = selected.prefix(while: { $0.isWhitespace }).count
      let trailingEnd = max(
        leading, selected.count - selected.reversed().prefix(while: { $0.isWhitespace }).count)
      let lower = text.index(start, offsetBy: leading)
      let upper = text.index(start, offsetBy: trailingEnd)
      let content = String(text[lower..<upper])
      return replace(
        lower, upper, marker + content + marker, marker.count..<(marker.count + content.count))
    case .heading, .bullet:
      let marker = self == .heading ? "# " : "- "
      let lineStart =
        text[..<start].lastIndex(where: { $0 == "\n" || $0 == "\r\n" }).map {
          text.index(after: $0)
        } ?? text.startIndex
      let lines = String(text[lineStart..<end]).components(separatedBy: "\n")
      let value = lines.enumerated().map { index, line in
        index == lines.count - 1 && index > 0 && line.isEmpty ? line : marker + line
      }.joined(separator: "\n")
      let lower = text.distance(from: lineStart, to: start) + marker.count
      return replace(lineStart, end, value, lower..<value.count)
    case .link:
      let label = selected.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "[", with: "\\[")
        .replacingOccurrences(of: "]", with: "\\]")
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
      let value = "[" + label + "](https://)"
      return replace(
        start, end, value, label.isEmpty ? 1..<1 : (label.count + 3)..<(value.count - 1))
    case .code:
      let longestRun = selected.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
      let multiline = selected.contains(where: \.isNewline)
      let fence = String(repeating: "`", count: max(multiline ? 3 : 1, longestRun + 1))
      if multiline {
        let opening =
          (start == text.startIndex || text[text.index(before: start)].isNewline ? "" : "\n")
          + fence
          + "\n"
        let closing = "\n" + fence + (end == text.endIndex || text[end].isNewline ? "" : "\n")
        return replace(
          start, end, opening + selected + closing, opening.count..<(opening.count + selected.count)
        )
      }
      let padded =
        selected.hasPrefix("`") || selected.hasSuffix("`")
        || (selected.hasPrefix(" ") && selected.hasSuffix(" ")
          && selected.contains(where: { $0 != " " }))
      let opening = fence + (padded ? " " : "")
      let closing = (padded ? " " : "") + fence
      return replace(
        start, end, opening + selected + closing, opening.count..<(opening.count + selected.count))
    }
  }
}

#if canImport(SwiftUI)
  import RaiunCore
  import SwiftUI

  struct DocumentEditorTools: View {
    @Binding var text: String
    @Binding var selection: TextSelection?
    @Binding var history: DocumentEditorHistory
    let markdown: Bool
    let enabled: Bool
    let identifier: String
    let onRestore: (DocumentEditorHistory.Field) -> Void

    var body: some View {
      ScrollView(.horizontal) {
        HStack(spacing: 8) {
          Button("Undo", systemImage: "arrow.uturn.backward") {
            guard enabled else { return }
            onRestore(
              history.undo(
                currentText: text,
                currentSelection: DocumentEditorHistory.selectionOffsets(selection, in: text)))
          }
          .disabled(!enabled || !history.canUndo)
          .accessibilityIdentifier(identifier + ".undo")
          Button("Redo", systemImage: "arrow.uturn.forward") {
            guard enabled else { return }
            onRestore(
              history.redo(
                currentText: text,
                currentSelection: DocumentEditorHistory.selectionOffsets(selection, in: text)))
          }
          .disabled(!enabled || !history.canRedo)
          .accessibilityIdentifier(identifier + ".redo")
          Button("Select all", systemImage: "selection.pin.in.out") {
            guard enabled else { return }
            selection = TextSelection(range: text.startIndex..<text.endIndex)
          }
          .disabled(text.isEmpty)
          .accessibilityIdentifier(identifier + ".select-all")
          if markdown {
            ForEach(DocumentSourceEdit.allCases, id: \.self) { command in
              Button(command.title, systemImage: command.symbol) { apply(command) }
                .accessibilityIdentifier(identifier + "." + command.rawValue)
            }
          }
        }
        .buttonStyle(.bordered)
        .labelStyle(.iconOnly)
        .controlSize(.large)
        .fixedSize(horizontal: false, vertical: true)
      }
      .fixedSize(horizontal: false, vertical: true)
      .disabled(!enabled)
      .accessibilityIdentifier(identifier + ".tools")
    }

    private func apply(_ command: DocumentSourceEdit) {
      guard enabled else { return }
      let original = text
      let range: Range<String.Index>
      if let selection {
        guard case .selection(let selected) = selection.indices else { return }
        range = selected
      } else {
        range = original.endIndex..<original.endIndex
      }
      // A programmatic replacement withdraws selection; refuse stale indices as a second boundary.
      guard range.lowerBound == original.endIndex || original.indices.contains(range.lowerBound),
        range.upperBound == original.endIndex || original.indices.contains(range.upperBound),
        let edited = command.apply(
          to: original,
          selection: original.distance(
            from: original.startIndex, to: range.lowerBound)..<original.distance(
              from: original.startIndex, to: range.upperBound))
      else { return }
      text = edited.text
      // The caller's validated setter may reject length, authority or preview-state changes.
      guard enabled, text.utf8.elementsEqual(edited.text.utf8) else { return }
      let accepted = text
      selection = TextSelection(
        range:
          accepted.index(
            accepted.startIndex, offsetBy: edited.selection.lowerBound)..<accepted.index(
            accepted.startIndex, offsetBy: edited.selection.upperBound))
    }
  }

  extension DocumentSourceEdit {
    var title: LocalizedStringKey {
      switch self {
      case .bold: "Bold"
      case .italic: "Italic"
      case .heading: "Heading"
      case .bullet: "Bulleted list"
      case .link: "Link"
      case .code: "Code"
      }
    }

    var symbol: String {
      switch self {
      case .bold: "bold"
      case .italic: "italic"
      case .heading: "textformat.size"
      case .bullet: "list.bullet"
      case .link: "link"
      case .code: "chevron.left.forwardslash.chevron.right"
      }
    }
  }

  extension DocumentEditorHistory {
    static func selectionOffsets(_ selection: TextSelection?, in text: String) -> Range<Int> {
      let cursor = text.count
      guard let selection, case .selection(let range) = selection.indices,
        isIndex(range.lowerBound, in: text), isIndex(range.upperBound, in: text)
      else { return cursor..<cursor }
      return text.distance(
        from: text.startIndex, to: range.lowerBound)..<text.distance(
          from: text.startIndex, to: range.upperBound)
    }

    static func textSelection(_ range: Range<Int>, in text: String) -> TextSelection {
      let lower = min(max(range.lowerBound, 0), text.count)
      let upper = min(max(range.upperBound, lower), text.count)
      let lowerIndex = text.index(text.startIndex, offsetBy: lower)
      guard lower != upper else { return TextSelection(insertionPoint: lowerIndex) }
      let upperIndex = text.index(text.startIndex, offsetBy: upper)
      return TextSelection(range: lowerIndex..<upperIndex)
    }

    private static func isIndex(_ index: String.Index, in text: String) -> Bool {
      index == text.endIndex || text.indices.contains(index)
    }
  }
#endif
