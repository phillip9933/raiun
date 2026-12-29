import Foundation
import RaiunCore
import SwiftUI

struct TextFileEditorView: View {
  @Environment(\.raiunTheme) private var theme
  let target: FileActionsTarget
  var opensInPreview = false
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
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
  @State private var offlineMarkdown: OfflineMarkdownCopy?
  @State private var previewingCloudSource = false
  @State private var copyReview: TextFileCopyReview?
  @State private var filesCopyReview: TextFilesCopyReview?
  @State private var activeFilesPicker: UUID?
  @State private var inputRevision = UUID()
  @State private var failure: String?
  @State private var pendingAction: Confirmation?
  @State private var attemptedLoad = false
  @State private var resolvedOlderDraft = false
  @State private var comparison: ExistingEditorComparison.Result?
  @State private var showsComparison = false
  @State private var readingPosition = MarkdownReadingPosition()
  @State private var saveAttempt: TextSaveAttempt?
  @State private var saveCompleted: ScanBatchUpload.Outcome?
  @State private var showsTransfer = false

  private enum Confirmation {
    case close, discardDraft
    var title: LocalizedStringKey {
      switch self {
      case .close: "Keep this draft?"
      case .discardDraft: "Discard the saved draft?"
      }
    }
  }

  private var current: Bool { !store.isUITest && target.isCurrent(in: store) }
  private var ready: Bool { current && scenePhase == .active }
  private var canEdit: Bool { ready && !needsDraftReview && saveAttempt == nil }
  private var draftSavedLocally: Bool { draft != nil && !unsaved }

  private var autosaveID: UUID? {
    ready && unsaved && handoff == nil && pendingAction == nil ? inputRevision : nil
  }

  private var needsDraftReview: Bool {
    guard let session, let draft, !resolvedOlderDraft else { return false }
    return !draft.baseETag.utf8.elementsEqual(session.document.baseETag.utf8)
      || !draft.originalURL.absoluteString.utf8.elementsEqual(target.item.url.absoluteString.utf8)
      || draft.hasUTF8BOM != session.document.hasUTF8BOM
  }

  private var unsaved: Bool {
    guard let session, !needsDraftReview, saveAttempt == nil else { return false }
    let previous = draft?.text ?? session.document.text
    return Data(previous.utf8) != textBytes
  }

  private var editorText: Binding<String> {
    Binding(
      get: { String(decoding: textBytes, as: UTF8.self) },
      set: { value in
        guard canEdit, let session, markdownPreview == nil else { return }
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
          if needsDraftReview {
            ScrollView {
              VStack(alignment: .leading, spacing: 12) {
                editorContext
                editorFooter
              }
              .frame(maxWidth: .infinity, alignment: .leading)
            }
          } else if let markdownPreview {
            if offlineMarkdown == nil {
              markdownModeButton
            }
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 12) {
                editorContext
                if let offlineMarkdown {
                  if store.isOfflineMarkdownCurrent(offlineMarkdown, target: target) {
                    Text("Saved offline copy · Read-only").font(.footnote)
                    MarkdownEditorPreview(blocks: markdownPreview)
                  }
                } else {
                  if previewingCloudSource { Text("Cloud file").font(.footnote) }
                  MarkdownEditorPreview(blocks: markdownPreview)
                  if !previewingCloudSource { editorFooter }
                }
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .scrollTargetLayout()
            }
            .scrollPosition(id: $readingPosition.block, anchor: .top)
            .onScrollPhaseChange { _, phase in
              if phase == .interacting { readingPosition.userScrolled = true }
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
              saveStatus
              if let failure { Text(verbatim: failure).font(.footnote) }
            } else {
              editorFooter
            }
          }
        }
      }
      .padding()
      .background(theme.canvas.ignoresSafeArea())
      .navigationTitle(
        offlineMarkdown != nil || (opensInPreview && markdownPreview != nil)
          ? LocalizedStringKey("Preview Markdown") : "Edit text"
      )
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
        case .discardDraft:
          Button("Discard", role: .destructive, action: discardDraft)
          Button("Cancel", role: .cancel) {}
        }
      } message: { confirmation in
        switch confirmation {
        case .close: EmptyView()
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
    .sheet(isPresented: $showsComparison) {
      if ready, let session, let draft, let comparison {
        NavigationStack {
          ScrollView {
            ExistingTextDraftComparisonView(
              cloud: session.document.text, draft: draft.text, difference: comparison,
              encodingChanged: draft.hasUTF8BOM != session.document.hasUTF8BOM
            )
            .padding()
          }
          .navigationTitle("Compare versions")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button("Close") { showsComparison = false }
            }
          }
        }
      }
    }
    .sheet(isPresented: $showsTransfer) {
      if let saveAttempt {
        ExistingEditorTransferDetails(
          transferID: saveAttempt.id, accountID: target.session.account.id, isCurrent: { ready })
      }
    }
    .task(id: saveAttempt?.id) { await observeSave() }
    .interactiveDismissDisabled(unsaved)
    .task(id: scenePhase) { await load() }
    .onChange(of: textSelection) { _, selection in
      guard markdownPreview == nil else { return }
      let value = String(decoding: textBytes, as: UTF8.self)
      history.updateSelection(
        text: value, selection: DocumentEditorHistory.selectionOffsets(selection, in: value))
    }
    .task(id: autosaveID) { [request = autosaveID] in
      do {
        try await TextFileDraftAutosave.write(
          request: request, current: { autosaveID },
          pause: { try await Task.sleep(for: .milliseconds(450)) },
          save: { _ = try writeDraft() })
      } catch is CancellationError {
        return
      } catch {
        if ready { failure = Self.userMessage(error) }
      }
    }
    .onChange(of: library.offlineRevision) { _, _ in
      if let offlineMarkdown, !store.isOfflineMarkdownCurrent(offlineMarkdown, target: target) {
        close()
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
      Text("The cloud file changed after this draft was saved.")
        .fixedSize(horizontal: false, vertical: true)
      Button("Compare versions", action: compareVersions)
      Button("Save as a new file", action: openCopy)
        .disabled(NewTextDraftKind(copyingTextNamed: target.item.name) == nil || !draftPathMatches)
    }
  }

  @ViewBuilder
  private var editorFooter: some View {
    saveStatus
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

  @ViewBuilder private var saveStatus: some View {
    if let attempt = saveAttempt {
      EditorTransferInlineStatus(
        transferID: attempt.id, accountID: target.session.account.id, result: saveCompleted)
      Button("View transfer") { showsTransfer = true }
    } else if needsDraftReview {
      Text("Needs review").font(.footnote)
    } else if unsaved {
      Text("Unsaved changes").font(.footnote)
    } else if draftSavedLocally {
      Text("Saved on this phone").font(.footnote)
    }
  }

  private var draftPathMatches: Bool {
    draft.map {
      $0.originalURL.absoluteString.utf8.elementsEqual(target.item.url.absoluteString.utf8)
    } == true
  }

  @ViewBuilder private var fileActions: some View {
    if !needsDraftReview, NewTextDraftKind(copyingTextNamed: target.item.name) != nil {
      Button("Save as", action: openCopy)
        .disabled(!ready || session == nil || needsDraftReview)
        .accessibilityIdentifier("text-editor.save-as")
    }
    if saveAttempt == nil, let personal = store.draftHandoffPersonal,
      store.folderDestination() != nil,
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
    if draft != nil && saveAttempt == nil {
      Button("Discard saved draft", role: .destructive) { confirm(.discardDraft) }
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
    guard canEdit, !previewingCloudSource, let session else { return false }
    return textBytes != Data(session.document.text.utf8)
  }

  private func switchMarkdownMode() {
    guard ready, session != nil, MarkdownPreviewBlock.supports(fileName: target.item.name)
    else { return }
    let text = String(decoding: textBytes, as: UTF8.self)
    if let blocks = markdownPreview {
      markdownPreview = nil
      if !previewingCloudSource || draft == nil,
        let range = readingPosition.selection(in: text, lines: blocks.map(\.sourceLine))
      {
        textSelection = DocumentEditorHistory.textSelection(range, in: text)
      }
      previewingCloudSource = false
      readingPosition = MarkdownReadingPosition()
    } else {
      let blocks = MarkdownPreviewBlock.render(text)
      let selection = textSelection.map { DocumentEditorHistory.selectionOffsets($0, in: text) }
      readingPosition = MarkdownReadingPosition(
        source: text, selection: selection, lines: blocks.map(\.sourceLine))
      typing = false
      markdownPreview = blocks
    }
  }

  private func load() async {
    guard ready, !attemptedLoad else { return }
    attemptedLoad = true
    do {
      let loaded = try await store.textEditorSession(target, ownerScene: sceneID)
      try Task.checkCancellation()
      guard ready else { return }
      session = loaded
      draft = loaded.saved
      textBytes = Data(
        (needsDraftReview ? loaded.document.text : draft?.text ?? loaded.document.text).utf8)
      let value = String(decoding: textBytes, as: UTF8.self)
      history.reset(text: value, selection: value.count..<value.count)
      if opensInPreview, !needsDraftReview,
        MarkdownPreviewBlock.supports(fileName: target.item.name)
      {
        previewingCloudSource = true
        markdownPreview = MarkdownPreviewBlock.render(loaded.document.text)
      }
    } catch is CancellationError {
      return
    } catch {
      if opensInPreview, ready, error as? CloudError == .network {
        do {
          let (copy, document) = try await store.readOfflineMarkdown(target, ownerScene: sceneID)
          guard ready, store.isOfflineMarkdownCurrent(copy, target: target) else { return }
          offlineMarkdown = copy
          markdownPreview = MarkdownPreviewBlock.render(document.text)
          return
        } catch {
          // Surface the original connection error if no exact saved copy is available.
        }
      }
      if ready { failure = Self.userMessage(error) }
    }
  }

  private func writeDraft() throws -> TextEditorDocument {
    guard let session, current, !needsDraftReview else {
      throw TextEditingAdmissionError.unavailable
    }
    let value = try session.document.replacingText(String(decoding: textBytes, as: UTF8.self))
    if value.hasChanges {
      if draft?.text.utf8.elementsEqual(value.text.utf8) != true {
        draft = try store.saveTextDraft(value, session: session, revision: draft?.revision)
      }
    } else if let draft {
      try store.discardTextDraft(draft, session: session)
      self.draft = nil
    }
    return value
  }

  private func openCopy() {
    guard ready, copyReview == nil, filesCopyReview == nil, let session else { return }
    let recovery = needsDraftReview ? draft : nil
    guard recovery == nil || draftPathMatches else { return }
    do {
      let snapshot =
        recovery == nil
        ? try session.document.replacingText(String(decoding: textBytes, as: UTF8.self))
        : session.document
      copyReview = try store.reviewTextCopy(
        snapshot, session: session, ownerScene: sceneID, recovering: recovery)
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
      saveCompleted = nil
      saveAttempt = try store.queueTextSave(value, session: session, draft: draft)
      typing = false
      failure = nil
    } catch { failure = Self.userMessage(error) }
  }

  private func requestClose() {
    if unsaved { confirm(.close) } else { close() }
  }

  private func confirm(_ action: Confirmation) {
    // Dismissing the prompt can resume autosave, but an earlier task cannot save its input.
    inputRevision = UUID()
    typing = false
    pendingAction = action
  }

  private func keepAndClose() {
    do {
      _ = try writeDraft()
      close()
    } catch { failure = Self.userMessage(error) }
  }

  private func compareVersions() {
    guard ready, let session, let draft else { return }
    comparison = ExistingEditorComparison.compare(cloud: session.document.text, draft: draft.text)
    showsComparison = true
  }

  private func observeSave() async {
    guard let saving = saveAttempt else { return }
    await store.library.waitForAccountTask(saving.id)
    guard !Task.isCancelled, ready, saveAttempt?.id == saving.id else { return }
    saveCompleted = saving.receipt.result
    switch saving.receipt.result {
    case .uploaded:
      if draft?.revision == saving.revision { draft = nil }
    case .notSent:
      failure = String(
        localized: "The file was not uploaded. Reopen it to check the latest version.")
    case .occupied, .unknown:
      failure = String(localized: "Reopen the file to verify the save before trying again.")
    }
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
      enabled: canEdit, identifier: "text-editor",
      onRestore: restoreEditorState)
    TextEditor(text: editorText, selection: $textSelection)
      .font(.system(.body, design: .monospaced))
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .focused($typing)
      .disabled(!canEdit)
      .accessibilityLabel("File text")
      .accessibilityIdentifier("text-editor.body")
      .raiunTextEditorSurface(showPrompt: textBytes.isEmpty && !needsDraftReview)
      .documentSourceLayout(editorText.wrappedValue)
  }

  private func restoreEditorState(_ state: DocumentEditorHistory.Field) {
    guard canEdit, let session, markdownPreview == nil,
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
    offlineMarkdown = nil
    previewingCloudSource = false
    readingPosition = MarkdownReadingPosition()
    comparison = nil
    showsComparison = false
    showsTransfer = false
    saveAttempt = nil
    saveCompleted = nil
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
