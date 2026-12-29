import Combine
import Foundation
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers

private final class LocalOCNoteAttempt: Sendable {
  private enum State: Equatable {
    case waiting, selected, revoked
  }

  private let state = Mutex(State.waiting)

  var isCurrent: Bool { state.withLock { $0 != .revoked } }

  func acceptSelection() -> Bool {
    state.withLock {
      guard $0 == .waiting else { return false }
      $0 = .selected
      return true
    }
  }

  func cancelSelection() -> Bool {
    state.withLock {
      guard $0 == .waiting else { return false }
      $0 = .revoked
      return true
    }
  }

  func revoke() { state.withLock { $0 = .revoked } }

  func requireCurrent() throws {
    try Task.checkCancellation()
    guard isCurrent else { throw CancellationError() }
  }
}

struct LocalOCNoteView: View {
  let access: LocalOCNoteAccess
  let cloudSelection: CloudOCNoteSelection?
  private let incoming: URL?

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @State private var attempt = LocalOCNoteAttempt()
  @State private var closed = false
  @State private var pickerStarted = false
  @State private var pickerPresented = false
  @State private var pickerDismissed = false
  @State private var pendingURL: URL?
  @State private var readRevision: UUID?
  @State private var work: Task<Void, Never>?
  @State private var owner: OCNoteReadOnlyController?
  @State private var ready = false
  @State private var failure: LocalizedStringKey?
  @State private var cloudReadFailed = false

  @State private var ownerID: UUID?
  @State private var editable = false
  @State private var document: Data?
  @State private var observedCopy: Data?
  @State private var baseline: Data?
  @State private var editorBusy = false
  @State private var copy: CopyRequest?
  @State private var showFolderPicker = false
  @State private var confirmClose = false
  @State private var notice: LocalizedStringKey?
  @State private var cloudEditor: ExistingCloudNoteSession?

  init(access: LocalOCNoteAccess, incoming: URL? = nil) {
    self.incoming = incoming
    self.access = access
    cloudSelection = nil
  }

  init(cloudSelection: CloudOCNoteSelection) {
    incoming = nil
    access = cloudSelection.access
    self.cloudSelection = cloudSelection
  }

  private struct CopyRequest {
    enum Phase: Equatable { case naming, picking, waiting, writing, resume }

    let bytes: Data
    let attempt = LocalOCNoteAttempt()
    var name = ""
    var nameTooLong = false
    var folder: URL?
    var phase: Phase = .naming
  }

  private enum Source {
    case files(URL)
    case cloud(CloudOCNoteSelection)
  }

  private var inputAdmitted: Bool {
    editable && ready && baseline != nil && !editorBusy && readIsCurrent
  }

  private var copyName: String? {
    guard let copy, !copy.nameTooLong else { return nil }
    let name = copy.name
    guard !name.isEmpty, !name.hasPrefix("."),
      name == name.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.contains("/"), !name.contains("\\"), !name.contains(":"),
      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }
    let filename = name.lowercased().hasSuffix(".ocnote") ? name : name + ".ocnote"
    return filename.utf8.count <= 255 ? filename : nil
  }

  private var accessIsCurrent: Bool {
    if let cloudSelection { return store.cloudOCNoteIsCurrent(cloudSelection) }
    return store.localOCNoteAccessIsCurrent(access)
  }

  private var title: LocalizedStringKey {
    if copy != nil { return "Save a copy" }
    return cloudSelection == nil ? "Local note" : "Read-only note"
  }

  private var readIsCurrent: Bool {
    guard let readRevision else { return true }
    return currentRead(readRevision)
  }

  var body: some View {
    NavigationStack {
      Group {
        if !closed && accessIsCurrent && readIsCurrent {
          if let copy {
            copyForm(copy.phase)
          } else {
            noteContent
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .privacySensitive()
      .navigationTitle(Text(title))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", role: .cancel, action: requestClose)
            .accessibilityIdentifier("local-note.close")
        }
        ToolbarItemGroup(placement: .keyboard) {
          if editable && owner != nil && copy == nil {
            Spacer()
            Button("Done") { owner?.dismissEditorKeyboard() }
          }
        }
        ToolbarItem(placement: .primaryAction) {
          if copy == nil && ready && !editable {
            if cloudSelection == nil {
              Button("Edit", action: beginEditing)
                .accessibilityIdentifier("local-note.edit")
            } else {
              Button("Edit note", action: openCloudEditor)
                .accessibilityIdentifier("cloud-note.edit")
            }
          }
        }
      }
    }
    .accessibilityIdentifier("screen.local-note")
    .interactiveDismissDisabled()
    .sheet(isPresented: $pickerPresented, onDismiss: didDismissPicker) {
      RaiunDocumentPicker(
        contentTypes: OCNoteImport.pickerContentTypes, asCopy: false,
        accessibilityIdentifier: "local-note.document-picker", onSelected: didSelect,
        onCancel: cancelPicker)
    }
    .sheet(isPresented: $showFolderPicker, onDismiss: folderPickerDismissed) {
      if let copy {
        RaiunDocumentPicker(
          contentTypes: [.folder], asCopy: false,
          accessibilityIdentifier: "local-note.folder-picker",
          onSelected: { selectFolder($0, attempt: copy.attempt) },
          onCancel: { cancelFolderPicker(copy.attempt) })
      }
    }
    .sheet(item: $cloudEditor) { session in
      NavigationStack {
        ExistingCloudNoteEditor(session: session, close: finishCloudEditor)
      }
    }
    .alert("Close this note?", isPresented: $confirmClose) {
      Button("Discard unsaved edits", role: .destructive, action: close)
      Button("Cancel", role: .cancel) {}
    } message: {
      if copy?.phase == .writing {
        Text("A copy may already exist. Check the selected folder before trying again.")
      } else {
        Text("Edits that have not been saved to a copy will be lost.")
      }
    }
    .task { advance() }
    .onChange(of: accessIsCurrent, initial: true) { _, current in
      if !current { close() }
    }
    .onChange(of: readIsCurrent) { _, current in
      if !current { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background || (phase != .active && readRevision != nil) {
        close()
      } else if phase == .active {
        advance()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
    ) { _ in
      if readRevision != nil { close() }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
    ) { _ in
      advance()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
    ) { _ in
      close()
    }
    .onDisappear { retire() }
  }

  private var noteContent: some View {
    VStack(spacing: 0) {
      ZStack {
        if let owner, let ownerID {
          OCNoteReadOnlyView(owner: owner)
            .id(ownerID)
            .allowsHitTesting(!editable || inputAdmitted)
            .accessibilityHidden(!ready || (editable && !inputAdmitted))
        }
        if let failure {
          VStack {
            Text(failure).accessibilityIdentifier("local-note.error")
            if owner == nil && editable && document != nil {
              Button("Retry", action: retryEditor)
            } else if owner == nil && cloudReadFailed {
              Button("Retry", action: retryCloudRead).disabled(work != nil)
            }
          }
          .padding()
        } else if !ready || (editable && baseline == nil) {
          ProgressView("Opening note…")
        }
      }
      if let notice {
        Text(notice)
          .padding()
          .accessibilityIdentifier("local-note.notice")
      }
      if editable && ready && baseline != nil {
        ViewThatFits {
          HStack { editorControls }
          VStack { editorControls }
        }
        .padding().frame(maxWidth: .infinity).background(.bar)
      }
    }
  }

  @ViewBuilder private var editorControls: some View {
    OCNoteFormattingMenu(format: format)
      .disabled(!inputAdmitted)
    Button("Save a copy", action: prepareCopy)
      .buttonStyle(.borderedProminent)
      .disabled(!inputAdmitted)
      .accessibilityIdentifier("local-note.save-copy")
  }

  private func copyForm(_ phase: CopyRequest.Phase) -> some View {
    Form {
      if phase == .naming {
        Section {
          TextField(
            "File name",
            text: Binding(
              get: { copy?.name ?? "" },
              set: { updateCopyName($0) })
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .accessibilityIdentifier("local-note.copy-name")
          if copy?.nameTooLong == true || (copy?.name.isEmpty == false && copyName == nil) {
            Text("Enter a valid file name.")
              .accessibilityIdentifier("local-note.copy-name-error")
          }
        } footer: {
          Text("Raiun adds the .ocnote extension.")
        }
        Button("Choose folder", action: showCopyFolderPicker)
          .disabled(copyName == nil)
          .accessibilityIdentifier("local-note.choose-folder")
      } else if phase == .writing {
        ProgressView("Saving a copy…")
      }
      if phase != .writing {
        Button("Cancel", role: .cancel, action: cancelCopy)
      }
    }
  }

  private func didSelect(_ urls: [URL]) {
    guard pickerStarted, !pickerDismissed, attempt.acceptSelection() else { return }
    guard accessIsCurrent, scenePhase != .background else {
      close()
      return
    }
    if urls.count == 1, let url = urls.first {
      pendingURL = url
    } else {
      failure = "Choose one .ocnote file."
    }
    pickerPresented = false
  }

  private func cancelPicker() {
    guard !pickerDismissed, attempt.cancelSelection() else { return }
    pickerPresented = false
  }

  private func didDismissPicker() {
    guard !closed else { return }
    pickerDismissed = true
    if pendingURL == nil && failure == nil {
      close()
    } else {
      advance()
    }
  }

  private func advance() {
    guard attempt.isCurrent, accessIsCurrent, scenePhase == .active,
      let revision = store.localOCNoteReadRevision(access)
    else { return }
    if let copy {
      switch copy.phase {
      case .waiting: writeCopy(copy, revision: revision)
      case .resume: resumeEditor(copy, revision: revision)
      default: break
      }
      return
    }
    if !pickerStarted {
      pickerStarted = true
      if let cloudSelection {
        readRevision = revision
        read(.cloud(cloudSelection), revision: revision)
      } else if let incoming, attempt.acceptSelection() {
        readRevision = revision
        read(.files(incoming), revision: revision)
      } else {
        pickerPresented = true
      }
      return
    }
    // Some providers inactivate the scene while their UI returns. Hold only the URL until both
    // the original picker is dismissed and the same admitted scene can start a new read.
    guard pickerDismissed, readRevision == nil, let url = pendingURL else { return }
    pendingURL = nil
    readRevision = revision
    read(.files(url), revision: revision)
  }

  private func retryCloudRead() {
    guard cloudReadFailed, let cloudSelection, let readRevision, currentRead(readRevision),
      work == nil
    else {
      return
    }
    failure = nil
    cloudReadFailed = false
    read(.cloud(cloudSelection), revision: readRevision)
  }

  private func read(_ source: Source, revision: UUID) {
    let attempt = attempt
    work = Task {
      defer { work = nil }
      do {
        let document: Data
        switch source {
        case .files(let url):
          document = try await store.readLocalOCNote(
            [url], access: access, revision: revision,
            requireCurrentAttempt: { try attempt.requireCurrent() })
        case .cloud(let selection):
          document = try await store.readCloudOCNote(selection, revision: revision)
        }
        try attempt.requireCurrent()
        guard currentRead(revision) else {
          close()
          return
        }
        mount(document, revision: revision, editable: incoming != nil)
      } catch {
        guard attempt.isCurrent else { return }
        guard currentRead(revision) else {
          close()
          return
        }
        if !Task.isCancelled {
          cloudReadFailed = cloudSelection != nil
          failure =
            cloudSelection == nil ? importFailure(error) : "This note could not be displayed."
        }
      }
    }
  }

  private func currentRead(_ revision: UUID) -> Bool {
    attempt.isCurrent && accessIsCurrent && scenePhase == .active && readRevision == revision
      && store.isLocalOCNoteReadCurrent(access, revision: revision)
  }

  private func presentation(editable: Bool) -> OCNoteReadOnlyController.Presentation {
    let dark = colorScheme == .dark
    return .init(
      label: editable ? String(localized: "Editable note") : String(localized: "Read-only note"),
      imageLabel: String(localized: "Image"),
      foreground: dark ? 0xFF_FFFF : 0, background: dark ? 0 : 0xFF_FFFF, dark: dark)
  }

  private func mount(_ bytes: Data, revision: UUID, editable: Bool) {
    detachOwner()
    document = bytes
    self.editable = editable
    readRevision = revision
    failure = nil
    cloudReadFailed = false
    let id = UUID()
    ownerID = id
    let admitted: @MainActor () -> Bool = {
      ownerID == id && currentRead(revision)
    }
    let onStatus: @MainActor (OCNoteReadOnlyController.Status) -> Void = { status in
      guard admitted() else { return }
      receiveStatus(status, revision: revision, ownerID: id)
    }
    let presentation = presentation(editable: editable)
    if editable {
      owner = OCNoteReadOnlyController(
        document: bytes, presentation: presentation, admitted: admitted,
        editingAdmitted: { admitted() && self.editable }, onStatus: onStatus)
    } else {
      owner = OCNoteReadOnlyController(
        document: bytes, presentation: presentation, admitted: admitted, onStatus: onStatus)
    }
  }

  private func detachOwner() {
    ownerID = nil
    owner?.revoke()
    owner = nil
    document = nil
    observedCopy = nil
    baseline = nil
    editorBusy = false
    ready = false
  }

  private func receiveStatus(
    _ status: OCNoteReadOnlyController.Status, revision: UUID, ownerID: UUID
  ) {
    switch status {
    case .ready:
      ready = true
      if editable { captureBaseline(revision: revision, ownerID: ownerID) }
    case .unsupported:
      preserveEditableSnapshot()
      failure = "This note uses an unsupported format."
    case .unavailable:
      if editable && baseline != nil {
        notice = "Retry opens the last captured copy. Recent edits may be missing."
      }
      preserveEditableSnapshot()
      cloudReadFailed = cloudSelection != nil
      failure = "This note could not be displayed."
    }
  }

  private func beginEditing() {
    guard cloudSelection == nil, !editable, ready, copy == nil, let document,
      let readRevision, currentRead(readRevision)
    else { return }
    notice = nil
    mount(document, revision: readRevision, editable: true)
  }

  private func openCloudEditor() {
    guard cloudEditor == nil, let cloudSelection, let document, let readRevision,
      currentRead(readRevision)
    else { return }
    do {
      cloudEditor = try store.existingCloudNoteSession(
        cloudSelection, revision: readRevision, originalBytes: document)
    } catch {
      notice = "This note could not be edited."
    }
  }

  private func finishCloudEditor(_ refresh: Bool) {
    cloudEditor = nil
    guard refresh, let cloudSelection else { return }
    close()
    Task { @MainActor in
      guard store.cloudOCNoteIsCurrent(cloudSelection) else { return }
      await store.refreshFolder()
    }
  }

  private func preserveEditableSnapshot() {
    let retryBytes = editable ? (observedCopy ?? document) : nil
    detachOwner()
    document = retryBytes
  }

  private func retryEditor() {
    guard editable, owner == nil, let document, let readRevision, currentRead(readRevision)
    else { return }
    notice = nil
    mount(document, revision: readRevision, editable: true)
  }

  private func captureBaseline(revision: UUID, ownerID: UUID) {
    guard let owner else { return }
    let started = owner.requestSnapshot { bytes in
      guard self.ownerID == ownerID, currentRead(revision) else { return }
      if let bytes, (try? OCNoteImport.validateBytes(bytes)) != nil {
        baseline = bytes
        // Only for an explicit retry in this admitted view. Save a copy always asks for a fresh snapshot.
        owner.observeChanges { changed in
          guard self.ownerID == ownerID, currentRead(revision), editable, let document,
            (try? OCNoteImport.validateBytes(changed)) != nil
          else { return }
          observedCopy = changed == bytes ? document : changed
        }
      } else {
        editingFailed(revision: revision)
      }
    }
    if !started { editingFailed(revision: revision) }
  }

  private func editingFailed(revision: UUID) {
    guard let document, currentRead(revision) else { return }
    mount(document, revision: revision, editable: false)
    notice = "This note could not be edited."
  }

  private func format(_ command: OCNoteFormattingCommand) {
    guard inputAdmitted, let owner, let ownerID, let readRevision else { return }
    notice = nil
    editorBusy = true
    let started = owner.sendFormatting(command) { queued in
      guard self.ownerID == ownerID, currentRead(readRevision) else { return }
      editorBusy = false
      if !queued { reportEditorError("Formatting could not be applied.", owner: owner) }
    }
    if !started {
      editorBusy = false
      reportEditorError("Formatting could not be applied.", owner: owner)
    }
  }

  private func prepareCopy() {
    guard inputAdmitted, let owner, let ownerID, let readRevision, let baseline, let document
    else { return }
    notice = nil
    editorBusy = true
    let started = owner.requestSnapshot { bytes in
      guard self.ownerID == ownerID, currentRead(readRevision) else { return }
      editorBusy = false
      guard let bytes, (try? OCNoteImport.validateBytes(bytes)) != nil else {
        reportEditorError("The note could not be prepared for copying.", owner: owner)
        return
      }
      // The pinned editor can normalize JSON. Preserve the imported bytes when its state agrees
      // with the baseline captured before native input was admitted.
      let snapshot = bytes == baseline ? document : bytes
      copy = CopyRequest(bytes: snapshot)
      detachOwner()
    }
    if !started {
      editorBusy = false
      reportEditorError("The note could not be prepared for copying.", owner: owner)
    }
  }

  private func reportEditorError(_ message: LocalizedStringKey, owner: OCNoteReadOnlyController) {
    if owner.recheckAdmission() {
      notice = message
    } else {
      preserveEditableSnapshot()
      failure = message
    }
  }

  private func updateCopyName(_ name: String) {
    let tooLong = name.utf8.count > 255
    copy?.nameTooLong = tooLong
    if !tooLong { copy?.name = name }
  }

  private func showCopyFolderPicker() {
    guard copy?.phase == .naming, copyName != nil,
      let readRevision, currentRead(readRevision)
    else { return }
    copy?.phase = .picking
    self.readRevision = nil
    showFolderPicker = true
  }

  private func selectFolder(_ urls: [URL], attempt: LocalOCNoteAttempt) {
    guard copy?.attempt === attempt, copy?.phase == .picking, accessIsCurrent,
      scenePhase != .background, attempt.acceptSelection()
    else { return }
    if urls.count == 1, let folder = urls.first {
      copy?.folder = folder
    } else {
      notice = "Choose one folder."
    }
    showFolderPicker = false
  }

  private func cancelFolderPicker(_ attempt: LocalOCNoteAttempt) {
    guard copy?.attempt === attempt, copy?.phase == .picking, attempt.cancelSelection()
    else { return }
    showFolderPicker = false
  }

  private func folderPickerDismissed() {
    guard copy?.phase == .picking, !closed else { return }
    copy?.phase = copy?.folder == nil ? .resume : .waiting
    advance()
  }

  private func cancelCopy() {
    guard let copy, copy.phase != .writing else { return }
    copy.attempt.revoke()
    if copy.phase == .picking {
      showFolderPicker = false
    } else {
      self.copy?.phase = .resume
      advance()
    }
  }

  private func writeCopy(_ request: CopyRequest, revision: UUID) {
    guard let folder = request.folder, let name = copyName, request.attempt.isCurrent else {
      notice = "This note copy could not be saved."
      resumeEditor(request, revision: revision)
      return
    }
    readRevision = revision
    copy?.phase = .writing
    work = Task {
      defer { work = nil }
      do {
        let savedName = try await store.exportLocalOCNote(
          bytes: request.bytes, basename: name, selection: [folder], access: access,
          revision: revision, requireCurrentAttempt: { try request.attempt.requireCurrent() })
        try request.attempt.requireCurrent()
        guard currentRead(revision), copy?.attempt === request.attempt else { return }
        guard savedName.utf8.elementsEqual(name.utf8) else {
          throw OCNoteExportError.publishUncertain
        }
        notice = "Note copy saved."
      } catch {
        guard currentRead(revision), request.attempt.isCurrent, !Task.isCancelled,
          copy?.attempt === request.attempt
        else { return }
        notice = exportFailure(error)
      }
      resumeEditor(request, revision: revision)
    }
  }

  private func resumeEditor(_ request: CopyRequest, revision: UUID) {
    guard attempt.isCurrent, copy?.attempt === request.attempt, accessIsCurrent,
      scenePhase == .active, store.isLocalOCNoteReadCurrent(access, revision: revision)
    else { return }
    request.attempt.revoke()
    copy = nil
    mount(request.bytes, revision: revision, editable: true)
  }

  private func exportFailure(_ error: Error) -> LocalizedStringKey {
    switch error as? OCNoteExportError {
    case .destinationExists?: "A file with this name already exists. Choose a different name."
    case .publishUncertain?, .cleanupFailed(publishMayHaveOccurred: true)?:
      "A copy may already exist. Check the selected folder before trying again."
    case .exclusivePublishUnavailable?: "This folder does not support creating a copy safely."
    default: "This note copy could not be saved."
    }
  }

  private func requestClose() {
    if editable || copy != nil {
      confirmClose = true
    } else {
      close()
    }
  }

  private func importFailure(_ error: Error) -> LocalizedStringKey {
    switch error as? OCNoteImportError {
    case .invalidSelection?: "Choose one .ocnote file."
    case .tooLarge?: "Local notes can be up to 256 KiB."
    case .invalidUTF8?: "This note uses an unsupported format."
    default: "This local note could not be opened."
    }
  }

  private func close() {
    guard !closed else { return }
    retire()
    dismiss()
  }

  private func retire() {
    closed = true
    attempt.revoke()
    pendingURL = nil
    readRevision = nil
    pickerPresented = false
    showFolderPicker = false
    cloudEditor?.close()
    cloudEditor = nil
    copy?.attempt.revoke()
    copy = nil
    work?.cancel()
    work = nil
    detachOwner()
    confirmClose = false
    failure = nil
    notice = nil
  }
}
