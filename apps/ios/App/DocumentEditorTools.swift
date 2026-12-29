import Foundation

enum DocumentEditorToolbarOrder {
  static let plainTextDefaults = ["undo", "redo", "select-all", "find"]
  static let markdownDefaults = [
    "bold", "italic", "heading", "bullet", "link", "code", "undo", "redo", "select-all", "find",
    "tasks", "quote", "numbered",
  ]

  static func defaults(markdown: Bool) -> [String] {
    markdown ? markdownDefaults : plainTextDefaults
  }

  static func normalized(_ ids: [String], markdown: Bool) -> [String] {
    let defaults = defaults(markdown: markdown)
    let allowed = Set(defaults)
    var result: [String] = []
    for id in ids where allowed.contains(id) && !result.contains(id) {
      result.append(id)
    }
    result.append(contentsOf: defaults.filter { !result.contains($0) })
    return result
  }

  static func decode(_ stored: String, markdown: Bool) -> [String] {
    normalized(stored.split(separator: ",").map(String.init), markdown: markdown)
  }

  static func encode(_ ids: [String], markdown: Bool) -> String {
    normalized(ids, markdown: markdown).joined(separator: ",")
  }

  static func moving(_ id: String, by offset: Int, in ids: [String], markdown: Bool) -> [String] {
    let order = normalized(ids, markdown: markdown)
    guard offset == -1 || offset == 1, let index = order.firstIndex(of: id) else { return order }
    let destination = index + offset
    guard order.indices.contains(destination) else { return order }
    var changed = order
    changed.insert(changed.remove(at: index), at: destination)
    return changed
  }

  static func inlineCount(availableWidth: CGFloat, actionCount: Int) -> Int {
    guard availableWidth.isFinite, availableWidth > 0, actionCount > 0 else { return 0 }
    let buttonWidth: CGFloat = 44
    let spacing: CGFloat = 8
    let slots = Int((availableWidth + spacing) / (buttonWidth + spacing))
    return min(actionCount, max(0, slots - 1))
  }
}

/// Source edits use character offsets so a toolbar never splits an emoji or a combining sequence.
enum DocumentSourceEdit: String, CaseIterable {
  case bold, italic, heading, bullet, link, code, tasks, quote, numbered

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
    case .heading, .bullet, .tasks, .quote, .numbered:
      let lineStart =
        text[..<start].lastIndex(where: \.isNewline).map {
          text.index(after: $0)
        } ?? text.startIndex
      let marker: String
      switch self {
      case .heading: marker = "# "
      case .tasks: marker = "- [ ] "
      case .quote: marker = "> "
      case .numbered: marker = "1. "
      default: marker = "- "
      }
      var value = marker
      var ordinal = 1
      let fragment = text[lineStart..<end]
      for index in fragment.indices {
        value.append(fragment[index])
        if fragment[index].isNewline && fragment.index(after: index) != end {
          ordinal += 1
          value += self == .numbered ? "\(ordinal). " : marker
        }
      }
      let lower = min(value.count, text.distance(from: lineStart, to: start) + marker.count)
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

  struct EditorActionOrderRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.raiunTheme) private var theme
    let title: LocalizedStringKey
    let id: String
    let identifier: String
    let isFirst: Bool
    let isLast: Bool
    let move: (Int) -> Void

    var body: some View {
      let layout =
        typeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        : AnyLayout(HStackLayout(spacing: 8))
      layout {
        Text(title)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        HStack(spacing: 8) {
          Button {
            move(-1)
          } label: {
            Label("Move action up", systemImage: "arrow.up")
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .disabled(isFirst)
          .accessibilityValue(Text(title))
          .accessibilityIdentifier(identifier + ".move-up." + id)
          Button {
            move(1)
          } label: {
            Label("Move action down", systemImage: "arrow.down")
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .disabled(isLast)
          .accessibilityValue(Text(title))
          .accessibilityIdentifier(identifier + ".move-down." + id)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .tint(theme.accent)
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier(identifier + ".order-row." + id)
    }
  }

  struct DocumentEditorTools: View {
    @Environment(\.raiunTheme) private var theme
    @Binding var text: String
    @Binding var selection: TextSelection?
    @Binding var history: DocumentEditorHistory
    @AppStorage private var storedOrder: String
    @State private var isEditingOrder = false
    @State private var navigating = false
    @State private var draftOrder: [String] = []
    let markdown: Bool
    let enabled: Bool
    let identifier: String
    let onRestore: (DocumentEditorHistory.Field) -> Void

    init(
      text: Binding<String>, selection: Binding<TextSelection?>,
      history: Binding<DocumentEditorHistory>, markdown: Bool, enabled: Bool,
      identifier: String, preferenceStore: UserDefaults? = nil,
      onRestore: @escaping (DocumentEditorHistory.Field) -> Void
    ) {
      _text = text
      _selection = selection
      _history = history
      self.markdown = markdown
      self.enabled = enabled
      self.identifier = identifier
      self.onRestore = onRestore
      let key = markdown ? "editor-toolbar-order.markdown" : "editor-toolbar-order.plain-text"
      _storedOrder = AppStorage(wrappedValue: "", key, store: preferenceStore)
    }

    private var actions: [ToolbarAction] {
      let undo = ToolbarAction(
        id: "undo", title: "Undo", symbol: "arrow.uturn.backward",
        isEnabled: enabled && history.canUndo
      ) {
        onRestore(
          history.undo(
            currentText: text,
            currentSelection: DocumentEditorHistory.selectionOffsets(selection, in: text)))
      }
      let redo = ToolbarAction(
        id: "redo", title: "Redo", symbol: "arrow.uturn.forward",
        isEnabled: enabled && history.canRedo
      ) {
        onRestore(
          history.redo(
            currentText: text,
            currentSelection: DocumentEditorHistory.selectionOffsets(selection, in: text)))
      }
      let selectAll = ToolbarAction(
        id: "select-all", title: "Select all", symbol: "selection.pin.in.out",
        isEnabled: enabled && !text.isEmpty
      ) {
        selection = TextSelection(range: text.startIndex..<text.endIndex)
      }
      let find = ToolbarAction(
        id: "find", title: "Find and navigate", symbol: "magnifyingglass",
        isEnabled: enabled && !text.isEmpty
      ) { navigating = true }
      var result = [undo, redo, selectAll, find]
      if markdown {
        result.append(
          contentsOf: DocumentSourceEdit.allCases.map { command in
            ToolbarAction(
              id: command.rawValue, title: command.title, symbol: command.symbol,
              isEnabled: enabled
            ) {
              apply(command)
            }
          })
      }
      return result
    }

    private var orderedActions: [ToolbarAction] {
      let byID = Dictionary(uniqueKeysWithValues: actions.map { ($0.id, $0) })
      return DocumentEditorToolbarOrder.decode(storedOrder, markdown: markdown).compactMap {
        byID[$0]
      }
    }

    var body: some View {
      GeometryReader { geometry in
        let ordered = orderedActions
        let visibleCount = DocumentEditorToolbarOrder.inlineCount(
          availableWidth: geometry.size.width, actionCount: ordered.count)
        HStack(spacing: 8) {
          ForEach(Array(ordered.prefix(visibleCount))) { action in
            toolbarButton(action)
          }
          moreMenu(hidden: Array(ordered.dropFirst(visibleCount)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(height: 44)
      .sheet(isPresented: $isEditingOrder) { orderEditor }
      .sheet(isPresented: $navigating) {
        if enabled {
          DocumentSourceNavigator(source: text, markdown: markdown) { original, value, range in
            guard enabled, text.utf8.elementsEqual(original.utf8) else { return false }
            if !value.utf8.elementsEqual(original.utf8) { text = value }
            guard enabled, text.utf8.elementsEqual(value.utf8) else { return false }
            selection = DocumentEditorHistory.textSelection(range, in: text)
            return true
          }
        }
      }
      .onChange(of: enabled) { _, active in
        if !active { navigating = false }
      }
    }

    private func toolbarButton(_ action: ToolbarAction) -> some View {
      Button(action: action.perform) {
        Image(systemName: action.symbol)
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(action.isEnabled ? theme.accent : theme.mutedText)
          .frame(width: 44, height: 44)
          .background(theme.surface, in: RoundedRectangle(cornerRadius: 10))
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(!action.isEnabled)
      .accessibilityLabel(Text(action.title))
      .accessibilityIdentifier(identifier + "." + action.id)
    }

    private func moreMenu(hidden: [ToolbarAction]) -> some View {
      Menu {
        ForEach(hidden) { action in
          Button(action.title, systemImage: action.symbol, action: action.perform)
            .disabled(!action.isEnabled)
            .accessibilityIdentifier(identifier + "." + action.id)
        }
        if !hidden.isEmpty { Divider() }
        Button("Rearrange actions", systemImage: "slider.horizontal.3") {
          draftOrder = DocumentEditorToolbarOrder.decode(storedOrder, markdown: markdown)
          isEditingOrder = true
        }
        .accessibilityIdentifier(identifier + ".rearrange")
      } label: {
        Image(systemName: "ellipsis")
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .accessibilityLabel("More editor actions")
      .accessibilityIdentifier(identifier + ".more")
    }

    private var orderEditor: some View {
      NavigationStack {
        List {
          ForEach(Array(draftOrder.enumerated()), id: \.element) { index, id in
            if let action = actions.first(where: { $0.id == id }) {
              EditorActionOrderRow(
                title: action.title, id: id, identifier: identifier,
                isFirst: index == 0, isLast: index == draftOrder.count - 1
              ) { offset in
                draftOrder = DocumentEditorToolbarOrder.moving(
                  id, by: offset, in: draftOrder, markdown: markdown)
              }
            }
          }
        }
        .navigationTitle("Rearrange actions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { isEditingOrder = false }
              .accessibilityIdentifier(identifier + ".order-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") {
              storedOrder = DocumentEditorToolbarOrder.encode(draftOrder, markdown: markdown)
              isEditingOrder = false
            }
            .accessibilityIdentifier(identifier + ".order-save")
          }
          ToolbarItem(placement: .bottomBar) {
            Button("Reset") {
              draftOrder = DocumentEditorToolbarOrder.defaults(markdown: markdown)
            }
            .disabled(draftOrder == DocumentEditorToolbarOrder.defaults(markdown: markdown))
            .accessibilityIdentifier(identifier + ".order-reset")
          }
        }
      }
      .presentationDetents([.large])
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

  private struct ToolbarAction: Identifiable {
    let id: String
    let title: LocalizedStringKey
    let symbol: String
    let isEnabled: Bool
    let perform: () -> Void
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
      case .tasks: "Checklist"
      case .quote: "Quote"
      case .numbered: "Numbered list"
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
      case .tasks: "checklist"
      case .quote: "text.quote"
      case .numbered: "list.number"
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
