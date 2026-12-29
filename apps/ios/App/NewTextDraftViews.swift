import Foundation
import RaiunCore
import SwiftUI
import UIKit

struct PrepareNewTextDraftView: View {
  let destination: OrdinaryFolderDestination
  let kind: NewTextDraftKind

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var verificationAttempt = UUID()
  @State private var closing = false
  @State private var session: NewTextDraftSession?
  @State private var failure: LocalizedStringKey?

  init(destination: OrdinaryFolderDestination, kind: NewTextDraftKind = .plainText) {
    self.destination = destination
    self.kind = kind
  }

  private var title: LocalizedStringKey {
    switch kind {
    case .plainText: "New text draft"
    case .markdown: "New Markdown draft"
    case .openCloudNote: "New OpenCloud note draft"
    }
  }

  private var current: Bool {
    guard !closing, scenePhase == .active else { return false }
    if let session { return store.isLocalTextDraftSessionCurrent(session) }
    return store.folderDestinationIsCurrent(destination)
  }

  var body: some View {
    NavigationStack {
      Group {
        if current {
          if let session {
            LocalDraftEditor(session: session, title: title, close: close)
              .id(session.id)
          } else {
            verificationForm
          }
        }
      }
    }
    .task(id: verificationAttempt) { await verifyFolder() }
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent { close() }
    }
    .onDisappear { clear() }
  }

  private var verificationForm: some View {
    Form {
      TextDraftOriginSection(
        account: destination.session.account.displayName,
        server: destination.session.account.server,
        space: destination.space.name, folder: destination.folderName)
      if let failure {
        Section {
          Text(failure).accessibilityIdentifier("text-draft.verification-error")
          Button("Retry") {
            self.failure = nil
            verificationAttempt = UUID()
          }
        }
      } else {
        Section { ProgressView("Verifying folder…") }
      }
    }
    .navigationTitle(Text(title))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel", role: .cancel, action: close)
      }
    }
  }

  private func close() {
    guard !closing else { return }
    closing = true
    clear()
    dismiss()
  }

  private func clear() {
    session = nil
    failure = nil
  }

  private func verifyFolder() async {
    guard current, session == nil else { return }
    do {
      let prepared = try await store.prepareNewTextDraft(
        in: destination, ownerScene: sceneID, kind: kind)
      guard !Task.isCancelled, current, store.isLocalTextDraftSessionCurrent(prepared) else {
        return
      }
      session = prepared
    } catch {
      guard !Task.isCancelled, current else { return }
      if error is URLError || error as? CloudError == .network {
        failure = "Connect to verify this folder before starting a draft."
      } else {
        failure = "This folder could not be verified for a draft."
      }
    }
  }
}

struct LocalTextDraftsView: View {
  static let listFailure: LocalizedStringKey =
    "Drafts could not be listed. Unlock your device and try again."

  let access: NewTextDraftAccess
  var openDraftFolder: (() -> Void)? = nil

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var inventory: NewTextDraftInventory?
  @State private var failure: LocalizedStringKey?
  @State private var pendingRemoval: NewTextDraftSummary?
  @State private var recoveries: NewTextDraftRecoveryInventory?
  @State private var recoveryFailure: LocalizedStringKey?
  @State private var pendingRecoveryRemoval: NewTextDraftRecovery.Summary?
  @State private var session: NewTextDraftSession?
  @State private var existingDrafts: ExistingDocumentDraftInventory?
  @State private var existingDraftsError = false

  private var current: Bool {
    scenePhase == .active && store.isLocalTextDraftAccessCurrent(access)
  }

  var body: some View {
    NavigationStack {
      Group {
        if current {
          if let session {
            LocalDraftEditor(
              session: session,
              title: draftTitle(session.kind),
              close: closeEditor
            )
            .id(session.id)
          } else {
            draftList
          }
        }
      }
    }
    .task { refresh() }
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent {
        clear()
        dismiss()
      }
    }
    .onDisappear { clear() }
  }

  private func draftTitle(_ kind: NewTextDraftKind) -> LocalizedStringKey {
    switch kind {
    case .plainText: "Text draft"
    case .markdown: "Markdown draft"
    case .openCloudNote: "OpenCloud note draft"
    }
  }

  private var draftList: some View {
    List {
      if let failure {
        Section {
          Text(failure).accessibilityIdentifier("text-drafts.error")
          Button("Retry") { refresh() }
        }
      }
      Section {
        QuickNoteFormat(preference: access.quickNoteFormatKey)
      }
      recoverySections
      ExistingDocumentDraftRows(
        access: access, inventory: existingDrafts, failed: existingDraftsError,
        openDraftFolder: openDraftFolder, refresh: refreshExistingDrafts
      ) { summary in
        do {
          session = try store.resumeDocumentDraft(summary, access: access)
        } catch {
          refreshChangedDrafts()
        }
      }
      if let inventory {
        if inventory.unreadableCount > 0 {
          Section { Text("Some drafts could not be read.") }
        }
        if inventory.drafts.isEmpty && inventory.unreadableCount == 0,
          let recoveries, recoveries.available.isEmpty, recoveries.outdated.isEmpty,
          recoveries.unreadableCount == 0, let existingDrafts,
          existingDrafts.drafts.isEmpty, !existingDrafts.hasSkippedRecords
        {
          ContentUnavailableView("No drafts on this device.", systemImage: "doc.text")
        }
        ForEach(inventory.drafts) { summary in
          Button {
            open(summary)
          } label: {
            VStack(alignment: .leading) {
              Text(verbatim: summary.filename).foregroundStyle(.primary)
              Text(verbatim: summary.origin.spaceName).font(.caption).foregroundStyle(.secondary)
              Text(verbatim: summary.origin.folderName).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
          }
          .contextMenu {
            if summary.textPublication == nil {
              Button("Delete", systemImage: "trash", role: .destructive) {
                pendingRemoval = summary
              }
            }
          }
          .accessibilityActions {
            if summary.textPublication == nil {
              Button("Delete", role: .destructive) { pendingRemoval = summary }
            }
          }
        }
      }
    }
    .accessibilityIdentifier("screen.text-drafts")
    .navigationTitle("Drafts")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Close", role: .cancel) { dismiss() }
      }
    }
    .confirmationDialog(
      "Delete draft?",
      isPresented: Binding(
        get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
      titleVisibility: .visible, presenting: pendingRemoval
    ) { summary in
      Button("Delete", role: .destructive) { remove(summary) }
    } message: { summary in
      Text(verbatim: summary.filename)
    }
    .confirmationDialog(
      "Discard recovery copy?",
      isPresented: Binding(
        get: { pendingRecoveryRemoval != nil },
        set: { if !$0 { pendingRecoveryRemoval = nil } }),
      titleVisibility: .visible, presenting: pendingRecoveryRemoval
    ) { summary in
      Button("Discard recovery copy", role: .destructive) { removeRecovery(summary) }
    } message: { _ in
      Text("This removes the recovery copy and keeps any separately saved draft.")
    }
    .privacySensitive()
  }

  @ViewBuilder private var recoverySections: some View {
    if let recoveryFailure {
      Section {
        Text(recoveryFailure)
        Button("Retry") { refreshRecoveries() }
      }
    }
    if let recoveries {
      if !recoveries.available.isEmpty {
        Section {
          ForEach(recoveries.available) { summary in
            HStack {
              Button {
                openRecovery(summary)
              } label: {
                recoveryLabel(summary)
              }
              .accessibilityIdentifier("draft-recovery.open")
              Spacer()
              Button("Discard recovery copy", systemImage: "trash", role: .destructive) {
                pendingRecoveryRemoval = summary
              }
              .labelStyle(.iconOnly)
              .buttonStyle(.borderless)
            }
            .buttonStyle(.borderless)
          }
        } header: {
          Text("Recover edits")
        } footer: {
          Text("Recover edits from this device. Save and upload are separate actions.")
        }
      }
      if !recoveries.outdated.isEmpty {
        Section {
          ForEach(recoveries.outdated) { summary in
            VStack(alignment: .leading) {
              recoveryLabel(summary)
              Button("Recover as a separate draft") { openRecovery(summary, separately: true) }
                .accessibilityIdentifier("draft-recovery.separate")
              Button("Discard recovery copy", role: .destructive) {
                pendingRecoveryRemoval = summary
              }
            }
            .buttonStyle(.borderless)
          }
        } header: {
          Text("Outdated recovery copies")
        } footer: {
          Text("The original draft changed. Recovering these edits leaves it untouched.")
        }
      }
      if recoveries.unreadableCount > 0 {
        Section { Text("Some recovery copies could not be read.") }
      }
    }
  }

  private func recoveryLabel(_ summary: NewTextDraftRecovery.Summary) -> some View {
    VStack(alignment: .leading) {
      if summary.basename.isEmpty {
        Text("Unnamed draft")
      } else {
        Text(verbatim: summary.basename)
      }
      Text(draftTitle(summary.kind)).font(.caption).foregroundStyle(.secondary)
      Text(verbatim: summary.origin.folderName).font(.caption).foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }

  private func refreshRecoveries() {
    guard current else { return }
    pendingRecoveryRemoval = nil
    recoveryFailure = nil
    do {
      recoveries = try store.newDraftRecoveries(access)
    } catch {
      recoveries = nil
      recoveryFailure = "Recovery copies could not be listed. Unlock your device and try again."
    }
  }

  private func openRecovery(_ summary: NewTextDraftRecovery.Summary, separately: Bool = false) {
    guard current else { return }
    do {
      let opened = try store.openNewDraftRecovery(summary, access: access, separately: separately)
      guard store.isLocalTextDraftSessionCurrent(opened) else { return }
      recoveryFailure = nil
      session = opened
    } catch TextDraftError.changed {
      refreshRecoveries()
      recoveryFailure = "The recovery copy or its saved draft changed. Check Drafts again."
    } catch {
      recoveryFailure = "This recovery copy could not be opened."
    }
  }

  private func removeRecovery(_ summary: NewTextDraftRecovery.Summary) {
    guard current else { return }
    do {
      try store.discardNewDraftRecovery(summary, access: access)
      refreshRecoveries()
    } catch TextDraftError.changed {
      refreshRecoveries()
      recoveryFailure = "The recovery copy or its saved draft changed. Check Drafts again."
    } catch {
      recoveryFailure = "The recovery copy could not be discarded."
    }
  }

  private func refresh() {
    guard current else { return }
    failure = nil
    pendingRemoval = nil
    refreshRecoveries()
    refreshExistingDrafts()
    do {
      inventory = try store.localTextDrafts(access)
    } catch {
      inventory = nil
      failure = Self.listFailure
    }
  }

  private func open(_ summary: NewTextDraftSummary) {
    guard current else { return }
    do {
      let opened = try store.openLocalTextDraft(summary, access: access)
      guard store.isLocalTextDraftSessionCurrent(opened) else { return }
      failure = nil
      session = opened
    } catch TextDraftError.changed {
      refreshChangedDrafts()
    } catch {
      failure = "This draft could not be opened."
    }
  }

  private func remove(_ summary: NewTextDraftSummary) {
    guard current else { return }
    do {
      try store.deleteLocalTextDraft(summary, access: access)
      refresh()
    } catch TextDraftError.changed {
      refreshChangedDrafts()
    } catch {
      failure = "This draft could not be deleted."
    }
  }

  private func refreshChangedDrafts() {
    refresh()
    if inventory != nil {
      failure = "This draft changed. Reopen the editor to use the current draft."
    }
  }

  private func closeEditor() {
    session = nil
    refresh()
  }

  private func refreshExistingDrafts() {
    guard current else { return }
    do {
      existingDrafts = try store.existingDocumentDrafts(access)
      existingDraftsError = false
    } catch {
      existingDrafts = nil
      existingDraftsError = true
    }
  }

  private func clear() {
    existingDrafts = nil
    existingDraftsError = false
    pendingRemoval = nil
    pendingRecoveryRemoval = nil
    recoveries = nil
    recoveryFailure = nil
    session = nil
    inventory = nil
    failure = nil
  }
}

struct LocalDraftEditor: View {
  let session: NewTextDraftSession
  let title: LocalizedStringKey
  let close: @MainActor () -> Void

  var body: some View {
    switch session.kind {
    case .plainText, .markdown:
      NewTextDraftEditor(session: session, title: title, close: close)
    case .openCloudNote:
      NewNoteDraftEditor(session: session, title: title, close: close)
    }
  }
}

private struct NewTextDraftEditor: View {
  let session: NewTextDraftSession
  let title: LocalizedStringKey
  let close: @MainActor () -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @State private var textSelection: TextSelection?
  @State private var history = DocumentEditorHistory()
  @State private var name = Data()
  @State private var text = Data()
  @State private var savedName = Data()
  @State private var savedText = Data()
  @State private var revision: UUID?
  @State private var failure: LocalizedStringKey?
  @State private var showSaved = false
  @State private var recoveryStatus: NewDraftRecoveryStatus = .idle
  @State private var confirmClose = false
  @State private var publishing = false
  @State private var handoff: EditorDraftHandoff?
  @Environment(\.isSceneCaptured) private var captured
  @State private var markdownPreview: [MarkdownPreviewBlock]?
  @State private var readingPosition = MarkdownReadingPosition()
  @State private var rejectedFields: Set<Field> = []
  @State private var closing = false
  @State private var loaded = false
  @FocusState private var focused: Field?

  private enum Field: Hashable {
    case name, text

    func maximumBytes(for kind: NewTextDraftKind) -> Int {
      switch self {
      case .name: kind == .markdown ? 252 : 251
      case .text: TextEditorDocument.maximumBytes
      }
    }

    var limitMessage: String {
      switch self {
      case .name: String(localized: "Enter a valid file name without an extension.")
      case .text: String(localized: "The editor supports files up to 256 KiB.")
      }
    }
  }

  private var current: Bool {
    !closing && scenePhase == .active && store.isLocalTextDraftSessionCurrent(session)
  }

  private var isMarkdown: Bool { session.kind == .markdown }

  private var documentLabel: LocalizedStringKey { isMarkdown ? "Markdown" : "Plain text" }

  private var nameHelp: LocalizedStringKey {
    isMarkdown
      ? "Enter a file name. Raiun adds the .md extension."
      : "Enter a file name. Raiun adds the .txt extension."
  }

  private var dirty: Bool {
    name != savedName || text != savedText || !rejectedFields.isEmpty
  }

  var body: some View {
    Group {
      if current {
        editorForm
      }
    }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Close", role: .cancel) {
          if dirty || session.hasRecoveryCheckpoint { confirmClose = true } else { exit() }
        }
        .disabled(publishing)
        .accessibilityIdentifier("text-draft.close")
      }
      ToolbarItemGroup(placement: .keyboard) {
        Spacer()
        Button("Done") { focused = nil }
      }
    }
    .interactiveDismissDisabled(dirty || session.hasRecoveryCheckpoint || publishing)
    .sheet(item: $handoff) { SendDraftView(review: $0) }
    .confirmationDialog("Save changes before closing?", isPresented: $confirmClose) {
      Button("Save on this device") { if save() { exit() } }
        .disabled(name.isEmpty || !rejectedFields.isEmpty)
      Button("Keep recovery copy") {
        checkpoint()
        if recoveryStatus == .saved { exit() }
      }
      Button("Discard unsaved edits", role: .destructive, action: discardAndExit)
      Button("Cancel", role: .cancel) {}
    }
    .onAppear {
      restore()
      if session.isQuickNote { focused = .text }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { exit() }
    }
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent { exit() }
    }
    .onDisappear { clear() }
    .onChange(of: textSelection) { _, selection in
      let value = String(decoding: text, as: UTF8.self)
      history.updateSelection(
        text: value, selection: DocumentEditorHistory.selectionOffsets(selection, in: value))
    }
    .privacySensitive()
  }

  private var editorForm: some View {
    Form {
      TextDraftOriginSection(
        account: store.selectedAccount?.displayName ?? "", server: session.origin.server,
        space: session.origin.spaceName,
        folder: session.resumed?.summary.folder ?? session.origin.folderName)
      if let draft = session.resumed {
        Text(verbatim: draft.summary.filename).font(.headline)
      } else {
        Section {
          TextField("File name", text: edit($name, field: .name))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focused, equals: .name)
            .disabled(publishing)
            .accessibilityIdentifier("text-draft.name")
          if name.isEmpty,
            let suggestion = QuickNoteName.suggestion(String(decoding: text, as: UTF8.self))
          {
            Button {
              edit($name, field: .name).wrappedValue = suggestion
            } label: {
              Label {
                Text(verbatim: suggestion).lineLimit(1)
              } icon: {
                Image(systemName: "wand.and.stars")
              }
            }
            .accessibilityHint("Use the first line as the file name")
            .disabled(publishing)
          }
          inputRejection(.name)
        } footer: {
          Text(nameHelp)
        }
      }
      Section(documentLabel) {
        if let markdownPreview {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
              MarkdownEditorPreview(blocks: markdownPreview)
            }.scrollTargetLayout()
          }
          .frame(minHeight: 280, idealHeight: 380, maxHeight: 480)
          .scrollPosition(id: $readingPosition.block, anchor: .top)
          .onScrollPhaseChange { _, phase in
            if phase == .interacting { readingPosition.userScrolled = true }
          }
          .accessibilityIdentifier("text-draft.markdown-preview")
        } else {
          DocumentEditorTools(
            text: edit($text, field: .text), selection: $textSelection, history: $history,
            markdown: isMarkdown, enabled: current && !publishing, identifier: "text-draft",
            onRestore: restoreEditorState)
          TextEditor(text: edit($text, field: .text), selection: $textSelection)
            .font(.system(.body, design: .monospaced))
            .documentSourceLayout(String(decoding: text, as: UTF8.self))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focused, equals: .text)
            .accessibilityLabel(Text(documentLabel))
            .disabled(publishing)
            .accessibilityIdentifier("text-draft.body")
            .raiunTextEditorSurface(showPrompt: text.isEmpty && !publishing)
          inputRejection(.text)
        }
        if isMarkdown {
          Button(markdownPreview == nil ? "Preview" : "Source") {
            let source = String(decoding: text, as: UTF8.self)
            if let blocks = markdownPreview {
              markdownPreview = nil
              if let range = readingPosition.selection(in: source, lines: blocks.map(\.sourceLine))
              {
                textSelection = DocumentEditorHistory.textSelection(range, in: source)
              }
              readingPosition = MarkdownReadingPosition()
            } else {
              let blocks = MarkdownPreviewBlock.render(source)
              let selection = textSelection.map {
                DocumentEditorHistory.selectionOffsets($0, in: source)
              }
              readingPosition = MarkdownReadingPosition(
                source: source, selection: selection, lines: blocks.map(\.sourceLine))
              markdownPreview = blocks
            }
            focused = nil
          }
          .disabled(publishing || rejectedFields.contains(.text))
          .accessibilityIdentifier("text-draft.markdown-mode")
        }
      }
      Section {
        Button("Save on this device") { _ = save() }
          .disabled(
            !current || publishing || name.isEmpty || !rejectedFields.isEmpty
              || (revision != nil && !dirty)
          )
          .accessibilityIdentifier("text-draft.save")
        if let failure {
          Text(failure).accessibilityIdentifier("text-draft.save-error")
        } else if showSaved {
          Text("Draft saved on this device.")
            .accessibilityIdentifier("text-draft.saved")
        }
        NewDraftRecoveryFeedback(status: recoveryStatus, retry: checkpoint)
      } footer: {
        Text("The editor supports files up to 256 KiB.")
      }
      if let revision, session.resumed == nil {
        PlainTextDraftPublicationSection(
          session: session, revision: revision, current: current, dirty: dirty,
          dismissKeyboard: { focused = nil }, publishing: $publishing)
      }
      if let personal = store.draftHandoffPersonal, store.draftUploadDestination(session) != nil {
        Button("Send draft") {
          focused = nil
          do {
            handoff = try store.reviewLocalHandoff(
              session, revision: revision, name: String(decoding: name, as: UTF8.self),
              body: text, personal: personal)
          } catch {
            failure = saveFailure(error)
          }
        }
        .disabled(!current || captured || name.isEmpty || !rejectedFields.isEmpty || publishing)
        .accessibilityIdentifier("text-draft.send")
      }
    }
    .scrollDismissesKeyboard(.interactively)
    .accessibilityIdentifier("screen.text-draft")
  }

  @ViewBuilder private func inputRejection(_ field: Field) -> some View {
    if rejectedFields.contains(field) {
      Text(verbatim: field.limitMessage)
    }
  }

  private func edit(_ value: Binding<Data>, field: Field) -> Binding<String> {
    Binding(
      get: { String(decoding: value.wrappedValue, as: UTF8.self) },
      set: { updated in
        guard current, !publishing, field != .text || markdownPreview == nil else { return }
        failure = nil
        showSaved = false
        guard updated.utf8.count <= field.maximumBytes(for: session.kind) else {
          rejectedFields.insert(field)
          UIAccessibility.post(notification: .announcement, argument: field.limitMessage)
          return
        }
        rejectedFields.remove(field)
        if field == .text {
          let currentText = String(decoding: value.wrappedValue, as: UTF8.self)
          history.edit(
            currentText: currentText,
            currentSelection: history.field.selection,
            nextText: updated,
            nextSelection: DocumentEditorHistory.selectionOffsets(textSelection, in: updated))
        }
        value.wrappedValue = Data(updated.utf8)
        checkpoint()
      })
  }

  private func restore() {
    guard current, !loaded else { return }
    loaded = true
    if let draft = session.resumed {
      revision = draft.summary.id
      savedName = Data(draft.summary.filename.utf8)
      savedText = draft.body
      name = savedName
      text = savedText
    } else if let saved = session.saved {
      revision = saved.summary.revision
      savedName = Data(saved.summary.basename.utf8)
      savedText = saved.body
      name = savedName
      text = savedText
    }
    if let recovery = session.initialRecovery {
      name = Data(recovery.summary.basename.utf8)
      text = recovery.body
      recoveryStatus = .saved
    }
    history.reset(text: String(decoding: text, as: UTF8.self))
  }

  private func restoreEditorState(_ state: DocumentEditorHistory.Field) {
    guard current, !publishing, markdownPreview == nil,
      state.text.utf8.count <= TextEditorDocument.maximumBytes
    else { return }
    text = Data(state.text.utf8)
    textSelection = DocumentEditorHistory.textSelection(state.selection, in: state.text)
    rejectedFields.remove(.text)
    failure = nil
    showSaved = false
    checkpoint()
  }

  private func checkpoint() {
    guard current, loaded, !publishing, dirty || session.hasRecoveryCheckpoint else { return }
    recoveryStatus = .saving
    do {
      try store.checkpointNewDraft(
        name: String(decoding: name, as: UTF8.self), body: text, in: session, revision: revision)
      recoveryStatus = .saved
    } catch {
      recoveryStatus = .failed
    }
  }

  private func discardAndExit() {
    guard current else { return }
    do {
      try store.removeNewDraftCheckpoint(session)
      exit()
    } catch {
      failure = "The recovery copy could not be discarded."
    }
  }

  private func save() -> Bool {
    guard current, !publishing, rejectedFields.isEmpty else { return false }
    focused = nil
    do {
      if session.resumed != nil {
        revision = try store.saveResumedDraft(session, body: text, revision: revision)
      } else {
        let saved = try store.saveLocalTextDraft(
          baseName: String(decoding: name, as: UTF8.self),
          text: String(decoding: text, as: UTF8.self), in: session, revision: revision)
        revision = saved.summary.revision
      }
      savedName = name
      savedText = text
      failure = nil
      showSaved = true
      do {
        try store.finishNewDraftSave(session)
        recoveryStatus = .idle
      } catch {
        recoveryStatus = .cleanupFailed
        return false
      }
      return true
    } catch {
      failure = saveFailure(error)
      showSaved = false
      return false
    }
  }

  private func saveFailure(_ error: Error) -> LocalizedStringKey {
    if let draftError = error as? NewTextDraftError {
      switch draftError {
      case .invalidFilename: return "Enter a valid file name without an extension."
      case .inventoryLimit: return "Remove a text draft before saving another."
      }
    }
    if let textError = error as? TextEditorError {
      return textError == .oversized
        ? "The editor supports files up to 256 KiB." : "The text contains unsupported characters."
    }
    if error as? TextDraftError == .changed {
      return "This draft changed. Reopen the editor to use the current draft."
    }
    return "The draft could not be saved. Check device storage and unlock Raiun."
  }

  private func exit() {
    guard !closing else { return }
    closing = true
    clear()
    close()
  }

  private func clear() {
    handoff = nil
    textSelection = nil
    readingPosition = MarkdownReadingPosition()
    history.reset()
    focused = nil
    confirmClose = false
    markdownPreview = nil
    rejectedFields = []
    name = Data()
    text = Data()
    savedName = Data()
    savedText = Data()
    revision = nil
    failure = nil
    showSaved = false
    recoveryStatus = .idle
  }
}

struct TextDraftOriginSection: View {
  @Environment(\.raiunTheme) private var theme
  let account: String
  let server: URL
  let space: String
  let folder: String

  var body: some View {
    Section("Destination") {
      row("Account", value: account)
      row("Server", value: server.absoluteString)
      row("Space", value: space)
      row("Folder", value: folder)
    }
  }

  private func row(_ label: LocalizedStringKey, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: value)
    }
    .accessibilityElement(children: .combine)
  }
}
