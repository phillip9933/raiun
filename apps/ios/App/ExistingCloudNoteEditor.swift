import Foundation
import RaiunCore
import SwiftUI

@MainActor
struct ExistingCloudNoteEditor: View {
  let session: ExistingCloudNoteSession
  let close: (Bool) -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.isSceneCaptured) private var captured
  @State private var handoff: EditorDraftHandoff?
  @State private var owner: OCNoteReadOnlyController?
  @State private var ownerID: UUID?
  @State private var baseline: Data?
  @State private var mountedBytes: Data?
  @State private var savedDraft: SavedCloudNoteDraft?
  @State private var copySnapshot: CloudNoteCopySnapshot?
  @State private var confirmation: Confirmation?
  @State private var work: Task<Void, Never>?
  @State private var busy = false
  @State private var ready = false
  @State private var editorFailure: LocalizedStringKey?
  @State private var retryable = false
  @State private var lostEditor = false
  @State private var closing = false
  @State private var replaced = false
  @State private var reloadRequired = false
  @State private var message: LocalizedStringKey?
  @State private var recoveryStatus: NewDraftRecoveryStatus = .idle
  @State private var comparisonVersion: NoteVersion = .cloud
  @State private var editorHeight: CGFloat = 320
  @State private var transferID: String?
  @State private var showsTransfer = false

  private enum NoteVersion: Hashable {
    case cloud, draft
  }

  private enum Confirmation: Equatable {
    case discard, close, closeAfterFailure

    var title: LocalizedStringKey {
      switch self {
      case .discard: "Discard the saved draft?"
      case .close, .closeAfterFailure: "Close this note?"
      }
    }
  }

  private var current: Bool {
    !closing && scenePhase == .active && store.existingNoteEditorIsCurrent(session)
  }
  private var latestOnly: Bool {
    savedDraft.map { !store.isExistingNoteDraftCurrent($0, session: session) } ?? false
  }
  private var inputAdmitted: Bool {
    current && !latestOnly && !replaced && !reloadRequired && baseline != nil && !busy
      && editorFailure == nil
      && copySnapshot == nil && handoff == nil
  }
  private var closeTitle: LocalizedStringKey { replaced ? "Done" : "Close" }
  private var item: CloudItem { session.selection.target.item }

  var body: some View {
    Group {
      if current {
        Form {
          TextDraftOriginSection(
            account: session.selection.target.session.account.displayName,
            server: session.selection.target.session.account.server,
            space: session.selection.target.space.name,
            folder: item.url.deletingLastPathComponent().lastPathComponent)
          Section {
            Text(verbatim: item.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("cloud-note-editor.filename")
            if latestOnly, let stale = savedDraft {
              recovery(stale)
            }
            editor
            if !latestOnly && !replaced && !reloadRequired && editorFailure == nil {
              editingControls
            }
            if let work {
              Button("Stop upload", role: .cancel) { work.cancel() }
                .accessibilityIdentifier("cloud-note-editor.cancel-upload")
            }
            if let transferID {
              Button("View transfer") { showsTransfer = true }
              if busy {
                EditorTransferInlineStatus(
                  transferID: transferID, accountID: session.selection.target.session.account.id,
                  result: nil)
              }
            }
            if let message {
              Text(message).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cloud-note-editor.status")
            }
          }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
          editorHeight = max(250, height * 0.76)
        }
      }
    }
    .navigationTitle("Edit note")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button(closeTitle, role: .cancel, action: askToClose)
          .disabled(busy)
          .accessibilityIdentifier("cloud-note-editor.close")
      }
      ToolbarItemGroup(placement: .keyboard) {
        Spacer()
        Button("Done") { owner?.dismissEditorKeyboard() }
      }
    }
    .sheet(item: $handoff) { SendDraftView(review: $0) }
    .sheet(item: $copySnapshot) { copy in
      ExistingCloudNoteCopySheet(session: session, snapshot: copy)
    }
    .sheet(isPresented: $showsTransfer) {
      if let transferID {
        ExistingEditorTransferDetails(
          transferID: transferID, accountID: session.selection.target.session.account.id,
          isCurrent: { current })
      }
    }
    .confirmationDialog(
      confirmation?.title ?? "Edit note",
      isPresented: Binding(
        get: { confirmation != nil },
        set: { if !$0 { confirmation = nil } }
      ), titleVisibility: .visible, presenting: confirmation
    ) { action in
      switch action {
      case .discard:
        Button("Discard draft", role: .destructive, action: discard)
      case .closeAfterFailure:
        Button("Close without saving", role: .destructive) { exit() }
      case .close:
        Button("Save on this device") { saveOnDevice(andClose: true) }
        Button("Discard unsaved edits", role: .destructive) {
          discardCheckpoint()
          exit()
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { action in
      if action == .closeAfterFailure {
        Text("Raiun couldn’t read your latest edits. Closing won’t save them.")
      }
    }
    .task { prepare() }
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent { exit() }
    }
    .onDisappear(perform: retire)
    .interactiveDismissDisabled()
    .privacySensitive()
    .accessibilityIdentifier("screen.cloud-note-editor")
  }

  private var editor: some View {
    ZStack(alignment: .topLeading) {
      if let owner, let ownerID {
        OCNoteReadOnlyView(owner: owner)
          .id(ownerID)
          .frame(height: editorHeight)
          .opacity(ready && (baseline != nil || latestOnly) ? 1 : 0)
          .allowsHitTesting(inputAdmitted || (latestOnly && ready))
          .accessibilityHidden(!ready || (baseline == nil && !latestOnly))
          .accessibilityIdentifier("cloud-note-editor.document")
      }
      if let editorFailure {
        VStack(alignment: .leading) {
          Text(editorFailure)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("cloud-note-editor.error")
          if retryable && !replaced && !reloadRequired {
            if lostEditor {
              Text("Retry opens the last captured copy. Recent edits may be missing.")
                .fixedSize(horizontal: false, vertical: true)
            }
            Button("Retry", action: retryEditor)
              .disabled(busy)
              .accessibilityIdentifier("cloud-note-editor.retry")
          }
        }
      } else if !ready || (baseline == nil && !latestOnly) {
        ProgressView("Opening note…")
      }
    }
  }

  @ViewBuilder private var editingControls: some View {
    OCNoteFormattingMenu(state: owner?.formatting.state, format: format)
      .disabled(!inputAdmitted)
    Button("Save on this device") { saveOnDevice(andClose: false) }
      .disabled(!inputAdmitted)
      .accessibilityIdentifier("cloud-note-editor.save-draft")
    Button("Save", action: prepareReplacement)
      .disabled(!inputAdmitted)
      .accessibilityIdentifier("cloud-note-editor.review-save")
    Button("Save as", action: openCopy)
      .disabled(!inputAdmitted || store.folderDestination() == nil)
      .accessibilityIdentifier("cloud-note-editor.save-as")
    if let personal = store.draftHandoffPersonal, store.folderDestination() != nil {
      Button("Send draft") {
        snapshot { bytes in
          guard !captured else { return }
          do {
            handoff = try store.reviewNoteHandoff(
              CloudNoteCopySnapshot(bytes: bytes, originalDraftRevision: savedDraft?.revision),
              session: session, scene: sceneID, personal: personal)
          } catch {
            message = "The encrypted copy could not be confirmed."
          }
        }
      }
      .disabled(!inputAdmitted || captured)
      .accessibilityIdentifier("cloud-note-editor.send")
    }
    switch recoveryStatus {
    case .saved:
      Text("Saved on this phone").font(.footnote)
    case .failed:
      NewDraftRecoveryFeedback(status: .failed, retryEnabled: inputAdmitted) {
        saveOnDevice(andClose: false)
      }
    default:
      EmptyView()
    }
    if savedDraft != nil {
      Button("Discard draft", role: .destructive) { confirmation = .discard }
        .disabled(busy)
        .accessibilityIdentifier("cloud-note-editor.discard-draft")
    }
  }

  private func recovery(_ draft: SavedCloudNoteDraft) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("The saved draft belongs to an earlier version of this note.")
        .fixedSize(horizontal: false, vertical: true)
      Picker("Compare versions", selection: $comparisonVersion) {
        Text("Cloud file").tag(NoteVersion.cloud)
        Text("My draft").tag(NoteVersion.draft)
      }
      .pickerStyle(.segmented)
      .onChange(of: comparisonVersion) { _, version in
        guard current, latestOnly else { return }
        let bytes = version == .cloud ? session.source.encodedBytes : draft.encodedBytes
        mount(bytes, editable: false)
      }
      if draft.originalURL.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8) {
        Button("Save as a new file") {
          copySnapshot = CloudNoteCopySnapshot(
            bytes: draft.encodedBytes, originalDraftRevision: draft.revision, isRecoveryCopy: true)
        }
        .accessibilityIdentifier("cloud-note-editor.recovery-copy")
      }
      Button("Discard draft", role: .destructive) { confirmation = .discard }
        .accessibilityIdentifier("cloud-note-editor.discard-draft")
    }
  }

  private func prepare() {
    guard current, owner == nil, editorFailure == nil else { return }
    savedDraft = session.initialDraft
    mountCurrentDraft()
  }

  private func retryEditor() {
    guard current, !busy, !replaced, !reloadRequired, owner == nil, retryable else { return }
    mountCurrentDraft()
  }

  private func mountCurrentDraft() {
    if latestOnly, let savedDraft {
      let bytes =
        comparisonVersion == .cloud ? session.source.encodedBytes : savedDraft.encodedBytes
      mount(bytes, editable: false)
    } else if let recoveryKey, let bytes = store.cloudNoteRecovery.restored(for: recoveryKey) {
      message = "Recovered unsaved edits. Save on this device to keep them."
      mount(bytes, editable: true)
    } else {
      recoveryStatus = savedDraft == nil ? .idle : .saved
      mount(savedDraft?.encodedBytes ?? session.source.encodedBytes, editable: true)
    }
  }

  private var recoveryKey: CloudNoteRecovery.Key? {
    guard !closing, scenePhase == .active else { return nil }
    return store.noteRecoveryKey(session, draftRevision: savedDraft?.revision)
  }

  private func checkpoint(_ bytes: Data) {
    guard let recoveryKey else { return }
    let previouslySaved = savedDraft?.encodedBytes ?? session.source.encodedBytes
    guard bytes != previouslySaved else {
      store.cloudNoteRecovery.discard(recoveryKey)
      if recoveryStatus == .failed { recoveryStatus = savedDraft == nil ? .idle : .saved }
      return
    }
    do {
      let saved = try persist(bytes)
      recoveryStatus = saved == nil ? .idle : .saved
    } catch {
      // This fallback retires with the scene. Only the protected checkpoint
      // survives backgrounding, lock, or process termination.
      store.cloudNoteRecovery.record(bytes, for: recoveryKey, savedBytes: previouslySaved)
      recoveryStatus = .failed
    }
  }

  private func discardCheckpoint() {
    if let recoveryKey { store.cloudNoteRecovery.discard(recoveryKey) }
  }

  private func mount(_ bytes: Data, editable: Bool) {
    owner?.revoke()
    baseline = nil
    ready = false
    editorFailure = nil
    retryable = false
    mountedBytes = bytes
    let id = UUID()
    ownerID = id
    let dark = colorScheme == .dark
    let presentation = OCNoteReadOnlyController.Presentation(
      label: editable ? String(localized: "Editable note") : String(localized: "Read-only note"),
      imageLabel: String(localized: "Image"),
      foreground: dark ? 0xFF_FFFF : 0, background: dark ? 0 : 0xFF_FFFF, dark: dark)
    let admit: @MainActor () -> Bool = { current && ownerID == id }
    let status: @MainActor (OCNoteReadOnlyController.Status) -> Void = { status in
      guard admit() else { return }
      switch status {
      case .ready:
        ready = true
        if editable { captureBaseline(ownerID: id) }
      case .unsupported:
        failEditor("This note uses an unsupported format.", retryable: false)
      case .unavailable:
        failEditor("This note could not be displayed.")
      }
    }
    if editable {
      owner = OCNoteReadOnlyController(
        document: bytes, presentation: presentation, admitted: admit, editingAdmitted: admit,
        onStatus: status)
    } else {
      owner = OCNoteReadOnlyController(
        document: bytes, presentation: presentation, admitted: admit, onStatus: status)
    }
  }

  private func captureBaseline(ownerID id: UUID) {
    let started = owner?.requestSnapshot { bytes in
      guard current, ownerID == id else { return }
      guard let bytes, (try? OCNoteImport.validateBytes(bytes)) != nil else {
        failEditor("This note could not be edited.")
        return
      }
      baseline = bytes
      let observing = owner?.observeChanges(onFailure: {
        guard current, ownerID == id, !replaced, !reloadRequired else { return }
        recoveryStatus = .failed
      }) { changed in
        guard current, ownerID == id, !replaced, !reloadRequired, let mountedBytes else { return }
        guard (try? OCNoteImport.validateBytes(changed)) != nil else {
          recoveryStatus = .failed
          return
        }
        checkpoint(changed == bytes ? mountedBytes : changed)
      }
      if observing != true { recoveryStatus = .failed }
    }
    if started != true { failEditor("This note could not be edited.") }
  }

  private func failEditor(_ failure: LocalizedStringKey, retryable: Bool = true) {
    lostEditor = lostEditor || baseline != nil
    ownerID = nil
    owner?.revoke()
    owner = nil
    ready = false
    baseline = nil
    mountedBytes = nil
    busy = work != nil
    editorFailure = failure
    self.retryable = retryable
  }

  private func format(_ command: OCNoteFormattingCommand) {
    guard inputAdmitted, let owner, let id = ownerID else { return }
    busy = true
    let started = owner.sendFormatting(command) { applied in
      guard current, ownerID == id else { return }
      busy = false
      if !applied { message = "Formatting could not be applied." }
    }
    if !started {
      busy = false
      message = "Formatting could not be applied."
    }
  }

  private func snapshot(
    onFailure: @escaping @MainActor () -> Void = {},
    completion: @escaping @MainActor (Data) -> Void
  ) {
    guard inputAdmitted, let owner, let baseline, let mountedBytes, let id = ownerID else { return }
    busy = true
    let started = owner.requestSnapshot { bytes in
      guard current, ownerID == id else { return }
      busy = false
      guard let bytes, (try? OCNoteImport.validateBytes(bytes)) != nil else {
        message = "The note could not be saved."
        recoveryStatus = .failed
        onFailure()
        return
      }
      let document = bytes == baseline ? mountedBytes : bytes
      checkpoint(document)
      completion(document)
    }
    if !started {
      busy = false
      message = "The note could not be saved."
      onFailure()
    }
  }

  private func persist(_ bytes: Data) throws -> SavedCloudNoteDraft? {
    if let savedDraft, savedDraft.encodedBytes == bytes { return savedDraft }
    if bytes == session.source.encodedBytes {
      if let savedDraft {
        try store.discardExistingNoteDraft(savedDraft.revision, session: session)
        discardCheckpoint()
        self.savedDraft = nil
      }
      return nil
    }
    let draft = try store.saveExistingNoteDraft(
      bytes, session: session, replacing: savedDraft?.revision)
    discardCheckpoint()
    savedDraft = draft
    return draft
  }

  private func saveOnDevice(andClose: Bool) {
    snapshot { bytes in
      do {
        let draft = try persist(bytes)
        recoveryStatus = draft == nil ? .idle : .saved
        if andClose {
          exit()
        } else {
          message = draft == nil ? "No changes to save." : "Draft saved on this device."
        }
      } catch {
        message = "The note could not be saved."
      }
    }
  }

  private func openCopy() {
    snapshot { bytes in
      copySnapshot = CloudNoteCopySnapshot(
        bytes: bytes, originalDraftRevision: savedDraft?.revision)
    }
  }

  private func prepareReplacement() {
    snapshot { bytes in
      do {
        guard let draft = try persist(bytes) else {
          message = "No changes to save."
          return
        }
        let pending = try store.reviewExistingNoteReplacement(session, revision: draft.revision)
        replace(pending)
      } catch {
        message = "The note could not be saved."
      }
    }
  }

  private func replace(_ pending: ExistingCloudNoteReview) {
    guard current, work == nil else { return }
    busy = true
    work = Task { @MainActor in
      defer {
        busy = false
        work = nil
      }
      do {
        let outcome = try await store.replaceExistingCloudNote(pending, session: session) {
          transferID = $0
        }
        guard current else { return }
        switch outcome {
        case .saved:
          replaced = true
          message = "Saved to cloud"
        case .notSent:
          message = "The note could not be uploaded. Your draft is still saved."
        case .needsRefresh:
          reloadRequired = true
          message = "Reopen the note to check the latest version. Your draft is still saved."
        case .unconfirmed:
          reloadRequired = true
          message = "The server may have saved the note. Reopen it to check the result."
        }
      } catch {
        guard current else { return }
        message = "The note could not be uploaded. Your draft is still saved."
      }
    }
  }

  private func discard() {
    guard current, !busy, let savedDraft else { return }
    do {
      try store.discardExistingNoteDraft(savedDraft.revision, session: session)
      discardCheckpoint()
      self.savedDraft = nil
      message = nil
      recoveryStatus = .idle
      comparisonVersion = .cloud
      mount(session.source.encodedBytes, editable: true)
    } catch {
      message = "The note could not be saved."
    }
  }

  private func askToClose() {
    guard inputAdmitted else {
      if lostEditor && editorFailure != nil {
        confirmation = .closeAfterFailure
      } else {
        exit()
      }
      return
    }
    snapshot(
      onFailure: { confirmation = .close },
      completion: { bytes in
        if bytes == (savedDraft?.encodedBytes ?? session.source.encodedBytes) {
          exit()
        } else {
          confirmation = .close
        }
      })
  }

  private func retire() {
    session.close()
    work?.cancel()
    owner?.revoke()
    owner = nil
    baseline = nil
    mountedBytes = nil
    savedDraft = nil
    showsTransfer = false
    transferID = nil
    handoff = nil
    copySnapshot = nil
    confirmation = nil
  }

  private func exit() {
    guard !closing else { return }
    closing = true
    retire()
    close(replaced || reloadRequired)
  }
}
