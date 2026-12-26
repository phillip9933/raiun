import Foundation
import RaiunCore
import SwiftUI

struct TextFileEditorView: View {
  @Environment(\.raiunTheme) private var theme
  let target: FileActionsTarget
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.isSceneCaptured) private var captured
  @State private var handoff: EditorDraftHandoff?
  @FocusState private var typing: Bool
  @State private var textSelection: TextSelection?
  @State private var history = DocumentEditorHistory()
  @State private var session: TextEditingSession?
  @State private var draft: SavedTextDraft?
  @State private var textBytes = Data()
  @State private var markdownPreview: [MarkdownPreviewBlock]?
  @State private var copyReview: TextFileCopyReview?
  @State private var filesCopyReview: TextFilesCopyReview?
  @State private var activeFilesPicker: UUID?
  @State private var inputRevision = UUID()
  @State private var failure: String?
  @State private var pendingAction: Confirmation?
  @State private var attemptedLoad = false
  @State private var resolvedOlderDraft = false

  private enum Confirmation {
    case close, useOlderDraft, discardDraft
    var title: LocalizedStringKey {
      switch self {
      case .close: "Keep this draft?"
      case .useOlderDraft: "Use the saved text?"
      case .discardDraft: "Discard the saved draft?"
      }
    }
  }

  private var current: Bool { !store.isUITest && target.isCurrent(in: store) }
  private var ready: Bool { current && scenePhase == .active }

  private var needsDraftReview: Bool {
    guard let session, let draft, !resolvedOlderDraft else { return false }
    return !draft.baseETag.utf8.elementsEqual(session.document.baseETag.utf8)
      || !draft.originalURL.absoluteString.utf8.elementsEqual(target.item.url.absoluteString.utf8)
      || draft.hasUTF8BOM != session.document.hasUTF8BOM
  }

  private var unsaved: Bool {
    guard let session, !needsDraftReview else { return false }
    let previous = draft?.text ?? session.document.text
    return Data(previous.utf8) != textBytes
  }

  private var editorText: Binding<String> {
    Binding(
      get: { String(decoding: textBytes, as: UTF8.self) },
      set: { value in
        guard ready, let session, !needsDraftReview, markdownPreview == nil else { return }
        do {
          _ = try session.document.replacingText(value)
          let current = String(decoding: textBytes, as: UTF8.self)
          history.edit(
            currentText: current,
            currentSelection: history.field.selection,
            nextText: value,
            nextSelection: DocumentEditorHistory.selectionOffsets(textSelection, in: value))
          let bytes = Data(value.utf8)
          if bytes != textBytes {
            textBytes = bytes
            inputRevision = UUID()
          }
          failure = nil
        } catch { failure = Self.userMessage(error) }
      })
  }

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 12) {
        if ready {
          if let markdownPreview {
            markdownModeButton
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 12) {
                editorContext
                MarkdownEditorPreview(blocks: markdownPreview)
                editorFooter
              }
              .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("text-editor.markdown-preview")
          } else {
            if !typing { editorContext }
            if session != nil {
              if !typing, MarkdownPreviewBlock.supports(fileName: target.item.name) {
                markdownModeButton
              }
              textEntry
            } else if failure == nil {
              ProgressView("Opening text file…")
            }
            if typing {
              if let failure { Text(verbatim: failure).font(.footnote) }
            } else {
              editorFooter
            }
          }
        }
      }
      .padding()
      .background(theme.canvas.ignoresSafeArea())
      .navigationTitle("Edit text")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", action: requestClose)
        }
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") { typing = false }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save).disabled(!canSave)
        }
      }
      .alert(
        pendingAction?.title ?? "Keep this draft?",
        isPresented: Binding(
          get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
        presenting: pendingAction
      ) { confirmation in
        switch confirmation {
        case .close:
          Button("Keep draft", action: keepAndClose)
          Button("Discard unsaved edits", role: .destructive, action: close)
          Button("Keep editing", role: .cancel) {}
        case .useOlderDraft:
          Button("Use draft", action: useOlderDraft)
          Button("Cancel", role: .cancel) {}
        case .discardDraft:
          Button("Discard", role: .destructive, action: discardDraft)
          Button("Cancel", role: .cancel) {}
        }
      } message: { confirmation in
        switch confirmation {
        case .close: EmptyView()
        case .useOlderDraft:
          Text(
            "The draft will replace the text shown in the editor. Save will replace the current server version if it has not changed again."
          )
        case .discardDraft:
          Text("The editor will return to the current server text.")
        }
      }
    }
    .sheet(item: $handoff) { SendDraftView(review: $0) }
    .sheet(item: $copyReview) { review in
      ServerDocumentCopySheet(
        originalName: review.originalName, kind: review.kind, destination: review.destination,
        accessibilityPrefix: "text-file-copy",
        isCurrent: { ready && store.textCopyIsCurrent(review) },
        saveCopy: { name, _ in try await store.saveTextCopy(review, basename: name) })
    }
    .sheet(item: $filesCopyReview) { review in
      TextFilesCopySheet(review: review, activePicker: $activeFilesPicker)
    }
    .interactiveDismissDisabled(unsaved)
    .task(id: scenePhase) { await load() }
    .onChange(of: textSelection) { _, selection in
      let value = String(decoding: textBytes, as: UTF8.self)
      history.updateSelection(
        text: value, selection: DocumentEditorHistory.selectionOffsets(selection, in: value))
    }
    .task(id: handoff == nil ? inputRevision : nil) {
      guard handoff == nil, ready, unsaved else { return }
      do {
        try await Task.sleep(for: .milliseconds(450))
        guard handoff == nil, ready, unsaved else { return }
        _ = try writeDraft()
      } catch is CancellationError {
        return
      } catch {
        if ready { failure = Self.userMessage(error) }
      }
    }
    .onChange(of: current) { _, available in
      if !available { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .inactive, let filesCopyReview,
        activeFilesPicker == filesCopyReview.id, filesCopyReview.ownsScene(sceneID),
        store.textFilesCopyIsCurrent(filesCopyReview)
      {
        return
      }
      if phase != .active { suspend() }
    }
    .onDisappear { clear() }
  }

  @ViewBuilder
  private var editorContext: some View {
    Text(verbatim: target.item.name).font(.headline)
      .fixedSize(horizontal: false, vertical: true)
    Text(verbatim: target.session.account.displayName + " · " + target.space.name)
      .fixedSize(horizontal: false, vertical: true)
    Text(verbatim: target.session.account.server.host ?? "")
      .font(.caption).foregroundStyle(theme.mutedText)
      .accessibilityLabel("Server: \(target.session.account.server.host ?? "")")
    if needsDraftReview {
      Text("The file changed after this draft was saved. The editor shows the current file.")
        .fixedSize(horizontal: false, vertical: true)
      Button("Use saved draft") { pendingAction = .useOlderDraft }
    }
  }

  @ViewBuilder
  private var editorFooter: some View {
    if session != nil && (draft != nil || OCNoteExport.textSuffix(for: target.item.name) != nil) {
      Menu {
        fileActions
      } label: {
        Text("More editor actions").frame(minHeight: 44).contentShape(Rectangle())
      }
      .accessibilityIdentifier("text-editor.actions")
    }
    if let failure { Text(verbatim: failure).fixedSize(horizontal: false, vertical: true) }
  }

  @ViewBuilder private var fileActions: some View {
    if NewTextDraftKind(copyingTextNamed: target.item.name) != nil {
      Button("Save as", action: openCopy)
        .disabled(!ready || session == nil || needsDraftReview)
        .accessibilityIdentifier("text-editor.save-as")
    }
    if let personal = store.draftHandoffPersonal, store.folderDestination() != nil,
      OCNoteExport.textSuffix(for: target.item.name) != nil
    {
      Button("Send draft") {
        guard let session, ready, !needsDraftReview, !captured else { return }
        do {
          let document = try session.document.replacingText(
            String(decoding: textBytes, as: UTF8.self))
          handoff = try store.reviewEditorHandoff(
            document, session: session, revision: draft?.revision, ownerScene: sceneID,
            personal: personal)
        } catch { failure = Self.userMessage(error) }
      }
      .disabled(!ready || session == nil || needsDraftReview || captured)
      .accessibilityIdentifier("text-editor.send")
    }
    if OCNoteExport.textSuffix(for: target.item.name) != nil {
      Button("Save a copy to Files", action: openFilesCopy)
        .disabled(!ready || session == nil || needsDraftReview)
        .accessibilityIdentifier("text-editor.save-to-files")
    }
    if draft != nil {
      Button("Discard saved draft", role: .destructive) { pendingAction = .discardDraft }
    }
  }

  private var markdownModeButton: some View {
    Button(action: switchMarkdownMode) {
      Group {
        if markdownPreview == nil {
          Text("Preview Markdown")
        } else {
          Text("Edit Markdown source")
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(minHeight: 44, alignment: .leading)
      .contentShape(Rectangle())
    }
    .accessibilityIdentifier("text-editor.markdown-mode")
  }

  private var canSave: Bool {
    guard ready, let session, !needsDraftReview else { return false }
    return textBytes != Data(session.document.text.utf8)
  }

  private func switchMarkdownMode() {
    guard ready, session != nil, MarkdownPreviewBlock.supports(fileName: target.item.name)
    else { return }
    textSelection = nil
    if markdownPreview != nil {
      markdownPreview = nil
    } else {
      markdownPreview = MarkdownPreviewBlock.render(String(decoding: textBytes, as: UTF8.self))
    }
  }

  private func load() async {
    guard ready, !attemptedLoad else { return }
    attemptedLoad = true
    do {
      let loaded = try await store.textEditorSession(target)
      try Task.checkCancellation()
      guard ready else { return }
      session = loaded
      draft = loaded.saved
      textBytes = Data(
        (needsDraftReview ? loaded.document.text : draft?.text ?? loaded.document.text).utf8)
      let value = String(decoding: textBytes, as: UTF8.self)
      history.reset(text: value, selection: value.count..<value.count)
    } catch is CancellationError {
      return
    } catch {
      if ready { failure = Self.userMessage(error) }
    }
  }

  private func writeDraft() throws -> TextEditorDocument {
    guard let session, current, !needsDraftReview else {
      throw TextEditingAdmissionError.unavailable
    }
    let value = try session.document.replacingText(String(decoding: textBytes, as: UTF8.self))
    if value.hasChanges {
      draft = try store.saveTextDraft(value, session: session, revision: draft?.revision)
    } else if let draft {
      try store.discardTextDraft(draft, session: session)
      self.draft = nil
    }
    return value
  }

  private func openCopy() {
    guard ready, !needsDraftReview, copyReview == nil, filesCopyReview == nil, let session else {
      return
    }
    do {
      let snapshot = try session.document.replacingText(String(decoding: textBytes, as: UTF8.self))
      copyReview = try store.reviewTextCopy(snapshot, session: session, ownerScene: sceneID)
    } catch {
      failure = Self.userMessage(error)
    }
  }

  private func openFilesCopy() {
    guard ready, !needsDraftReview, copyReview == nil, filesCopyReview == nil, let session else {
      return
    }
    do {
      filesCopyReview = try store.reviewTextFilesCopy(
        text: String(decoding: textBytes, as: UTF8.self), session: session,
        resolvedDraftRevision: resolvedOlderDraft ? session.saved?.revision : nil,
        ownerScene: sceneID)
    } catch {
      failure = Self.userMessage(error)
    }
  }

  private func save() {
    guard canSave, let session else { return }
    do {
      let value = try writeDraft()
      guard let draft else { throw TextEditingAdmissionError.notQueued }
      try store.queueTextSave(value, session: session, draft: draft)
      close()
    } catch { failure = Self.userMessage(error) }
  }

  private func requestClose() {
    if unsaved { pendingAction = .close } else { close() }
  }

  private func keepAndClose() {
    do {
      _ = try writeDraft()
      close()
    } catch { failure = Self.userMessage(error) }
  }

  private func useOlderDraft() {
    guard ready, let session, let draft else { return }
    do {
      _ = try session.document.replacingText(draft.text)
      textSelection = nil
      markdownPreview = nil
      textBytes = Data(draft.text.utf8)
      history.reset(text: draft.text)
      resolvedOlderDraft = true
      failure = nil
    } catch { failure = Self.userMessage(error) }
  }

  private func discardDraft() {
    guard ready, let session, let draft else { return }
    do {
      try store.discardTextDraft(draft, session: session)
      if session.saved?.revision == draft.revision { resolvedOlderDraft = true }
      self.draft = nil
      textSelection = nil
      markdownPreview = nil
      textBytes = Data(session.document.text.utf8)
      history.reset(text: session.document.text)
      inputRevision = UUID()
      failure = nil
    } catch { failure = Self.userMessage(error) }
  }

  @ViewBuilder private var textEntry: some View {
    Text("File text")
      .font(.subheadline)
      .foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityHidden(true)
    DocumentEditorTools(
      text: editorText, selection: $textSelection, history: $history,
      markdown: MarkdownPreviewBlock.supports(fileName: target.item.name),
      enabled: ready && !needsDraftReview, identifier: "text-editor",
      onRestore: restoreEditorState)
    TextEditor(text: editorText, selection: $textSelection)
      .font(.system(.body, design: .monospaced))
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .focused($typing)
      .disabled(needsDraftReview)
      .accessibilityLabel("File text")
      .accessibilityIdentifier("text-editor.body")
      .raiunTextEditorSurface(showPrompt: textBytes.isEmpty && !needsDraftReview)
  }

  private func restoreEditorState(_ state: DocumentEditorHistory.Field) {
    guard ready, let session, !needsDraftReview, markdownPreview == nil,
      let document = try? session.document.replacingText(state.text)
    else { return }
    textBytes = Data(document.text.utf8)
    textSelection = DocumentEditorHistory.textSelection(state.selection, in: document.text)
    inputRevision = UUID()
    failure = nil
  }

  private func suspend() {
    if unsaved && current {
      do { _ = try writeDraft() } catch {
        store.library.message = "The editor closed before the latest draft changes could be saved."
      }
    }
    close()
  }

  private func close() {
    clear()
    dismiss()
  }

  private func clear() {
    typing = false
    textSelection = nil
    history.reset()
    handoff = nil
    copyReview = nil
    filesCopyReview = nil
    activeFilesPicker = nil
    markdownPreview = nil
    textBytes = Data()
    draft = nil
    session = nil
    failure = nil
    pendingAction = nil
  }

  private static func userMessage(_ error: Error) -> String {
    if let error = error as? TextDraftError { return error.localizedDescription }
    if let error = error as? TextEditingAdmissionError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    if let error = error as? FileDownloadError { return error.localizedDescription }
    switch error as? TextEditorError {
    case .oversized: return "The editor supports files up to 256 KiB."
    case .binaryContent, .malformedUTF8: return "This file does not contain supported UTF-8 text."
    default: return "This file could not be opened in the text editor."
    }
  }
}
