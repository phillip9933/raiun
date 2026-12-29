#if DEBUG
  import RaiunCore
  import SwiftUI

  /// DEV-LIMIT(IOS-027): Paired synthetic route for the actual shared editor controls only.
  @MainActor
  struct DocumentEditorUndoUITestFixture: View {
    static var enabled: Bool {
      let arguments = ProcessInfo.processInfo.arguments
      return arguments.contains("--ui-testing")
        && arguments.contains("--ui-document-editor-history-test")
    }

    @State private var text = "Storm"
    @State private var selection: TextSelection?
    @State private var history = DocumentEditorHistory(text: "Storm", selection: 0..<5)

    private let preferences: UserDefaults? = {
      let key = "RAIUN_UI_EDITOR_TOOLBAR_FIXTURE"
      guard let value = ProcessInfo.processInfo.environment[key], let id = UUID(uuidString: value)
      else { return nil }
      return UserDefaults(suiteName: "app.raiun.ios.editor-fixture.\(id.uuidString)")
    }()

    private var editorText: Binding<String> {
      Binding(
        get: { text },
        set: { updated in
          history.edit(
            currentText: text, currentSelection: history.field.selection,
            nextText: updated,
            nextSelection: DocumentEditorHistory.selectionOffsets(selection, in: updated))
          text = updated
        })
    }

    var body: some View {
      if let preferences, ProcessInfo.processInfo.arguments.contains("--ui-note-formatting-test") {
        OCNoteFormattingMenu(format: { _ in })
          .defaultAppStorage(preferences)
          .dynamicTypeSize(.accessibility2)
          .padding()
      } else {
        textEditor
      }
    }

    private var textEditor: some View {
      VStack(alignment: .leading, spacing: 16) {
        Text("Synthetic text editor")
        DocumentEditorTools(
          text: editorText, selection: $selection, history: $history,
          markdown: true, enabled: true, identifier: "undo-fixture",
          preferenceStore: preferences,
          onRestore: restore
        )
        .frame(maxWidth: 350)
        TextEditor(text: editorText, selection: $selection)
          .accessibilityLabel("Synthetic editor")
          .accessibilityIdentifier("undo-fixture.editor")
        Text(verbatim: text)
          .accessibilityIdentifier("undo-fixture.content")
        let offsets = DocumentEditorHistory.selectionOffsets(selection, in: text)
        Text(verbatim: "\(offsets.lowerBound):\(offsets.upperBound)")
          .accessibilityIdentifier("undo-fixture.selection")
      }
      .padding()
      .onAppear {
        selection = TextSelection(range: text.startIndex..<text.endIndex)
      }
      .onChange(of: selection) { _, value in
        history.updateSelection(
          text: text, selection: DocumentEditorHistory.selectionOffsets(value, in: text))
      }
    }

    private func restore(_ field: DocumentEditorHistory.Field) {
      text = field.text
      selection = DocumentEditorHistory.textSelection(field.selection, in: field.text)
    }
  }
#endif
