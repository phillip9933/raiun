import SwiftUI

@MainActor @Observable
final class OCNoteFormattingIndicator {
  var state: OCNoteFormattingState?
}

struct OCNoteFormattingMenu: View {
  var state: OCNoteFormattingState? = nil
  let format: @MainActor (OCNoteFormattingCommand) -> Void

  @AppStorage("editor-toolbar-order.ocnote") private var savedOrder = ""
  @ScaledMetric(relativeTo: .body) private var scaledControlExtent: CGFloat = 44
  @State private var draftOrder: [String] = []
  @State private var editingOrder = false

  private struct Action: Identifiable {
    let command: OCNoteFormattingCommand
    let title: LocalizedStringKey
    let symbol: String

    var id: String { command.rawValue }
  }

  private let actions: [Action] = [
    Action(command: .bold, title: "Bold", symbol: "bold"),
    Action(command: .italic, title: "Italic", symbol: "italic"),
    Action(command: .underline, title: "Underline", symbol: "underline"),
    Action(command: .strike, title: "Strikethrough", symbol: "strikethrough"),
    Action(command: .heading1, title: "Heading 1", symbol: "1.square"),
    Action(command: .heading, title: "Heading 2", symbol: "2.square"),
    Action(command: .heading3, title: "Heading 3", symbol: "3.square"),
    Action(command: .bullets, title: "Bulleted list", symbol: "list.bullet"),
    Action(command: .numbered, title: "Numbered list", symbol: "list.number"),
    Action(command: .tasks, title: "Checklist", symbol: "checklist"),
    Action(command: .quote, title: "Quote", symbol: "text.quote"),
    Action(command: .undo, title: "Undo", symbol: "arrow.uturn.backward"),
    Action(command: .redo, title: "Redo", symbol: "arrow.uturn.forward"),
  ]

  private var orderedActions: [Action] {
    let byID = Dictionary(uniqueKeysWithValues: actions.map { ($0.id, $0) })
    let ids = OCNoteFormattingOrder.ordered(
      defaults: actions.map(\.id), saved: savedOrder.split(separator: ",").map(String.init))
    return ids.compactMap { byID[$0] }
  }

  private var controlExtent: CGFloat { min(64, max(44, scaledControlExtent)) }

  var body: some View {
    GeometryReader { proxy in
      let commands = orderedActions
      let slots = min(CGFloat(commands.count + 1), proxy.size.width / controlExtent)
      let visibleCount = max(0, Int(slots) - 1)
      HStack(spacing: 0) {
        ForEach(Array(commands.prefix(visibleCount))) { action in
          actionButton(action)
        }
        overflowMenu(hidden: Array(commands.dropFirst(visibleCount)))
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(minWidth: controlExtent, minHeight: controlExtent, maxHeight: controlExtent)
    .sheet(isPresented: $editingOrder) {
      NavigationStack {
        List(Array(draftOrder.enumerated()), id: \.element) { entry in
          let (index, id) = entry
          if let action = actions.first(where: { $0.id == id }) {
            HStack {
              Label(action.title, systemImage: action.symbol)
              Spacer(minLength: 12)
              Button {
                move(id, by: -1)
              } label: {
                Image(systemName: "arrow.up")
                  .frame(minWidth: 44, minHeight: 44)
                  .contentShape(Rectangle())
              }
              .accessibilityLabel("Move up")
              .disabled(index == 0)
              Button {
                move(id, by: 1)
              } label: {
                Image(systemName: "arrow.down")
                  .frame(minWidth: 44, minHeight: 44)
                  .contentShape(Rectangle())
              }
              .accessibilityLabel("Move down")
              .disabled(index == draftOrder.count - 1)
            }
          }
        }
        .navigationTitle("Formatting")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { editingOrder = false }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") {
              savedOrder = draftOrder.joined(separator: ",")
              editingOrder = false
            }
          }
        }
      }
      .presentationDetents([.medium, .large])
    }
  }

  private func available(_ command: OCNoteFormattingCommand) -> Bool {
    state?.available(command) ?? (command != .undo && command != .redo)
  }

  private func actionButton(_ action: Action) -> some View {
    Button {
      format(action.command)
    } label: {
      Image(systemName: action.symbol)
        .font(.system(size: 19))
        .frame(width: controlExtent, height: controlExtent)
        .background(
          Color.accentColor.opacity(state?.active.contains(action.command) == true ? 0.16 : 0),
          in: RoundedRectangle(cornerRadius: 10)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!available(action.command))
    .accessibilityAddTraits(state?.active.contains(action.command) == true ? .isSelected : [])
    .accessibilityLabel(action.title)
    .accessibilityIdentifier("ocnote.formatting.\(action.id)")
  }

  private func overflowMenu(hidden: [Action]) -> some View {
    Menu {
      ForEach(hidden) { action in
        Button {
          format(action.command)
        } label: {
          Label(
            action.title,
            systemImage: state?.active.contains(action.command) == true
              ? "checkmark" : action.symbol)
        }
        .disabled(!available(action.command))
      }
      if !hidden.isEmpty { Divider() }
      Button("Edit", systemImage: "arrow.up.arrow.down") {
        draftOrder = orderedActions.map(\.id)
        editingOrder = true
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 19))
        .frame(width: controlExtent, height: controlExtent)
        .contentShape(Rectangle())
    }
    .accessibilityLabel("Formatting")
    .accessibilityIdentifier("ocnote.formatting.overflow")
  }

  private func move(_ id: String, by offset: Int) {
    guard let index = draftOrder.firstIndex(of: id) else { return }
    let destination = index + offset
    guard draftOrder.indices.contains(destination) else { return }
    draftOrder.swapAt(index, destination)
  }
}
