import Foundation
import RaiunCore
import SwiftUI

@MainActor
struct NewNoteDraftEditor: View {
  let session: NewTextDraftSession
  let title: LocalizedStringKey
  let close: @MainActor () -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @FocusState private var nameFocused: Bool
  @State private var owner: OCNoteReadOnlyController?
  @State private var ownerID: UUID?
  @State private var name = ""
  @State private var savedName = ""
  @State private var nameTooLong = false
  @State private var revision: UUID?
  @State private var originalBytes: Data?
  @State private var savedBytes = NewNoteDraftEditor.emptyNote
  @State private var capture = OCNoteCapturedBody()
  @State private var recoveryStatus: NewDraftRecoveryStatus = .idle
  @State private var baseline: Data?
  @State private var busy = false
  @State private var editorFailure: LocalizedStringKey?
  @State private var retryable = false
  @State private var message: LocalizedStringKey?
  @State private var confirmClose = false
  @State private var confirmUpload = false
  @State private var uploadReview: DraftUploadReview?
  @State private var uploadTask: Task<Void, Never>?
  @State private var uploadID: UUID?
  @State private var publication: NewNotePublicationMarker?
  @State private var checkingPublication = false
  @State private var uploadUncertain = false
  @State private var handoff: EditorDraftHandoff?
  @Environment(\.isSceneCaptured) private var captured
  @State private var closing = false

  private static let emptyNote = Data(#"{"type":"doc","content":[{"type":"paragraph"}]}"#.utf8)
  private static let maximumBasenameBytes = 248

  private var current: Bool {
    !closing && scenePhase == .active && session.kind == .openCloudNote
      && store.isLocalTextDraftSessionCurrent(session)
  }

  private var inputAdmitted: Bool { current && baseline != nil && !busy }
  private var canSave: Bool { !name.isEmpty && !nameTooLong }
  private var nameChanged: Bool { nameTooLong || !name.utf8.elementsEqual(savedName.utf8) }
  private var editsPending: Bool { nameChanged || capture.current != savedBytes }

  init(
    session: NewTextDraftSession, title: LocalizedStringKey, close: @escaping @MainActor () -> Void
  ) {
    self.session = session
    self.title = title
    self.close = close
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
        Button("Close", role: .cancel, action: requestClose)
          .disabled(busy)
          .accessibilityIdentifier("note-draft.close")
      }
      ToolbarItemGroup(placement: .keyboard) {
        Spacer()
        Button("Done") {
          nameFocused = false
          owner?.dismissEditorKeyboard()
        }
      }
    }
    .interactiveDismissDisabled()
    .sheet(item: $handoff) { SendDraftView(review: $0) }
    .confirmationDialog("Save changes before closing?", isPresented: $confirmClose) {
      if inputAdmitted {
        Button("Save on this device") { save(andClose: true) }
          .disabled(!canSave)
        Button("Keep recovery copy") { saveRecovery(andClose: true) }
      } else if session.hasRecoveryCheckpoint {
        Button("Keep last recovery copy and close") {
          guard current, !busy, !inputAdmitted, session.hasRecoveryCheckpoint else { return }
          exit()
        }
      }
      Button("Discard unsaved edits", role: .destructive, action: discardAndExit)
      Button("Cancel", role: .cancel) {}
    } message: {
      if !inputAdmitted {
        Text("Raiun couldn’t read your latest edits. Closing won’t save them.")
      }
    }
    .alert("Upload note?", isPresented: $confirmUpload, presenting: uploadReview) { review in
      Button("Upload") { startUpload(review) }
      Button("Cancel", role: .cancel) { uploadReview = nil }
    } message: { review in
      Text(
        "Upload \(review.filename) to \(review.destination.folderName) in \(review.destination.space.name)?"
      )
    }
    .onAppear(perform: mount)
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent { exit() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { exit() }
    }
    .onDisappear(perform: clear)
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
          TextField("File name", text: nameInput)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($nameFocused)
            .disabled(busy)
            .accessibilityIdentifier("note-draft.name")
          if name.isEmpty, let bytes = capture.current, let title = QuickNoteName.fromNote(bytes) {
            Button {
              nameInput.wrappedValue = title
            } label: {
              Label {
                Text(verbatim: title).lineLimit(1)
              } icon: {
                Image(systemName: "wand.and.stars")
              }
            }
            .accessibilityHint("Use the first line as the file name")
            .disabled(busy)
          }
          if nameTooLong {
            Text("Enter a valid file name without an extension.")
          }
        } footer: {
          Text("Raiun adds the .ocnote extension.")
        }
      }
      Section {
        editorContent
        ViewThatFits(in: .horizontal) {
          HStack { editorControls }
          VStack(alignment: .leading, spacing: 12) { editorControls }
        }
        if let uploadTask {
          Button(checkingPublication ? "Cancel" : "Stop upload", role: .cancel) {
            uploadTask.cancel()
          }
          .accessibilityIdentifier("note-draft.stop-upload")
        }
        if let personal = store.draftHandoffPersonal, store.draftUploadDestination(session) != nil {
          Button("Send draft") {
            nameFocused = false
            snapshot { bytes in
              guard !captured else { return }
              guard let bytes, let baseline, let originalBytes else {
                message = "This note could not be edited."
                return
              }
              do {
                handoff = try store.reviewLocalHandoff(
                  session, revision: revision, name: name,
                  body: bytes == baseline ? originalBytes : bytes, personal: personal)
              } catch {
                message = "The encrypted copy could not be confirmed."
              }
            }
          }
          .disabled(!inputAdmitted || !canSave || captured || publication != nil || uploadUncertain)
          .accessibilityIdentifier("note-draft.send")
        }
        NewDraftRecoveryFeedback(
          status: recoveryStatus, retryEnabled: inputAdmitted
        ) { saveRecovery(andClose: false) }
        if let message {
          Text(message)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("note-draft.message")
        }
      } footer: {
        Text("The editor supports files up to 256 KiB.")
        Text(
          "Changes that aren’t in a recovery copy can be lost when Raiun locks or this window becomes inactive."
        )
      }
    }
    .accessibilityIdentifier("screen.note-draft")
  }

  private var editorContent: some View {
    ZStack(alignment: .topLeading) {
      if let owner, let ownerID {
        OCNoteReadOnlyView(owner: owner)
          .id(ownerID)
          .containerRelativeFrame(.vertical) { height, _ in max(220, height * 0.62) }
          .opacity(baseline == nil ? 0 : 1)
          .allowsHitTesting(inputAdmitted)
          .accessibilityHidden(baseline == nil)
          .accessibilityIdentifier("note-draft.body")
      }
      if let editorFailure {
        VStack(alignment: .leading) {
          Text(editorFailure)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("note-draft.editor-error")
          if retryable {
            if capture.current == nil {
              Text("Retry opens the last captured copy. Recent edits may be missing.")
                .fixedSize(horizontal: false, vertical: true)
            }
            Button("Retry", action: retryEditor)
              .disabled(busy)
              .accessibilityIdentifier("note-draft.retry")
          }
        }
      } else if baseline == nil {
        ProgressView("Opening note…")
      }
    }
  }

  @ViewBuilder private var editorControls: some View {
    OCNoteFormattingMenu(state: owner?.formatting.state, format: format)
      .disabled(!inputAdmitted)
      .accessibilityIdentifier("note-draft.format")
    Button("Save on this device") { save(andClose: false) }
      .buttonStyle(.borderedProminent)
      .fixedSize(horizontal: false, vertical: true)
      .disabled(!inputAdmitted || !canSave)
      .accessibilityIdentifier("note-draft.save")
    if let publication, store.draftUploadDestination(session) != nil {
      Button("Check upload destination") { checkUpload(publication) }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(!current || busy)
        .accessibilityIdentifier("note-draft.check-upload")
    } else if store.draftUploadDestination(session) != nil {
      Button("Upload saved draft", action: reviewUpload)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(!inputAdmitted || revision == nil || uploadUncertain || editsPending)
        .accessibilityIdentifier("note-draft.review-upload")
    } else if publication != nil {
      Text("Open the draft’s destination folder in Files to check the upload.")
        .fixedSize(horizontal: false, vertical: true)
    } else if revision != nil && session.resumed == nil {
      Text("Open the original folder in Files before uploading this draft.")
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var nameInput: Binding<String> {
    Binding(
      get: { name },
      set: { value in
        guard current, !busy else { return }
        nameTooLong = value.utf8.count > Self.maximumBasenameBytes
        if !nameTooLong {
          name = value
          if let bytes = capture.current { checkpoint(bytes) }
        }
        message = nil
      })
  }

  private func mount() {
    guard current, owner == nil, editorFailure == nil else { return }
    let saved = session.savedNote
    savedName = session.resumed?.summary.filename ?? saved?.summary.basename ?? ""
    let recovery = session.initialRecovery
    name = recovery?.summary.basename ?? savedName
    if recovery != nil { recoveryStatus = .saved }
    revision = session.resumed?.summary.id ?? saved?.summary.revision
    publication = saved?.summary.notePublication
    uploadUncertain = publication != nil
    savedBytes = session.resumed?.body ?? saved?.body ?? Self.emptyNote
    let bytes = recovery?.body ?? savedBytes
    capture.record(bytes)
    mountEditor(bytes)
  }

  private func retryEditor() {
    guard current, !busy, owner == nil, retryable, let bytes = capture.last else { return }
    mountEditor(bytes)
  }

  private func mountEditor(_ bytes: Data) {
    originalBytes = bytes
    editorFailure = nil
    retryable = false
    let id = UUID()
    ownerID = id
    let dark = colorScheme == .dark
    let presentation = OCNoteReadOnlyController.Presentation(
      label: String(localized: "Editable note"), imageLabel: String(localized: "Image"),
      foreground: dark ? 0xFF_FFFF : 0, background: dark ? 0 : 0xFF_FFFF, dark: dark)
    let admitted: @MainActor () -> Bool = { current && ownerID == id }
    owner = OCNoteReadOnlyController(
      document: bytes, presentation: presentation, admitted: admitted,
      editingAdmitted: admitted, onStatus: { status in receive(status, ownerID: id) })
  }

  private func receive(_ status: OCNoteReadOnlyController.Status, ownerID id: UUID) {
    guard current, ownerID == id else { return }
    switch status {
    case .ready:
      let started = owner?.requestSnapshot { bytes in
        guard current, ownerID == id else { return }
        guard let bytes, (try? OCNoteImport.validateBytes(bytes)) != nil else {
          failEditor("This note could not be edited.")
          return
        }
        baseline = bytes
        if capture.current == nil, let originalBytes { checkpoint(originalBytes) }
        let observing = owner?.observeChanges(onFailure: {
          guard current, ownerID == id else { return }
          recoveryObservationFailed()
        }) { changed in
          guard current, ownerID == id, let baseline, let originalBytes else { return }
          guard (try? OCNoteImport.validateBytes(changed)) != nil else {
            recoveryObservationFailed()
            return
          }
          checkpoint(changed == baseline ? originalBytes : changed)
        }
        if observing != true { recoveryObservationFailed() }
      }
      if started != true { failEditor("This note could not be edited.") }
    case .unsupported:
      failEditor("This note uses an unsupported format.", retryable: false)
    case .unavailable:
      failEditor("This note could not be displayed.")
    }
  }

  private func format(_ command: OCNoteFormattingCommand) {
    guard inputAdmitted, let owner, let id = ownerID else { return }
    busy = true
    message = nil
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

  private func requestClose() {
    guard current else {
      exit()
      return
    }
    if busy {
      confirmClose = true
      return
    }
    guard inputAdmitted else {
      if editsPending || session.hasRecoveryCheckpoint || recoveryStatus == .failed {
        confirmClose = true
      } else {
        exit()
      }
      return
    }
    snapshot { bytes in
      if bytes != nil, !editsPending, !session.hasRecoveryCheckpoint {
        exit()
      } else {
        confirmClose = true
      }
    }
  }

  private func save(andClose: Bool) {
    guard inputAdmitted, canSave else { return }
    message = nil
    snapshot { bytes in
      guard let bytes, let baseline, let originalBytes else {
        message = "This note could not be edited."
        return
      }
      // The editor can normalize JSON without changing the note.
      let body = bytes == baseline ? originalBytes : bytes
      do {
        if session.resumed != nil {
          revision = try store.saveResumedDraft(session, body: body, revision: revision)
        } else {
          let saved = try store.saveLocalNoteDraft(
            baseName: name, body: body, in: session, revision: revision)
          revision = saved.summary.revision
          savedName = saved.summary.basename
        }
        self.baseline = bytes
        self.originalBytes = body
        savedBytes = body
        capture.record(body)
        message = "Draft saved on this device."
        do {
          try store.finishNewDraftSave(session)
          recoveryStatus = .idle
          if andClose { exit() }
        } catch {
          recoveryStatus = .cleanupFailed
        }
      } catch is CancellationError {
        exit()
      } catch {
        if error as? TextDraftError == .changed {
          message = "This draft changed. Reopen the editor to use the current draft."
        } else if error as? NewTextDraftError == .invalidFilename {
          message = "Enter a valid file name without an extension."
        } else if error as? NewTextDraftError == .inventoryLimit {
          message = "Remove a text draft before saving another."
        } else {
          message = "The draft could not be saved. Check device storage and unlock Raiun."
        }
      }
    }
  }

  private func checkpoint(_ bytes: Data) {
    guard current else { return }
    capture.record(bytes)
    guard editsPending || session.hasRecoveryCheckpoint else {
      recoveryStatus = .idle
      return
    }
    recoveryStatus = .saving
    do {
      try store.checkpointNewDraft(name: name, body: bytes, in: session, revision: revision)
      recoveryStatus = .saved
    } catch {
      recoveryStatus = .failed
    }
  }

  private func recoveryObservationFailed() {
    // A filename edit must not mark the last known body as the current recovery copy.
    capture.invalidate()
    recoveryStatus = .failed
  }

  private func saveRecovery(andClose: Bool) {
    guard inputAdmitted else { return }
    recoveryStatus = .saving
    snapshot { bytes in
      guard bytes != nil else { return }
      if andClose && (recoveryStatus == .saved || !editsPending) { exit() }
    }
  }

  private func discardAndExit() {
    guard current else { return }
    do {
      try store.removeNewDraftCheckpoint(session)
      exit()
    } catch {
      message = "The recovery copy could not be discarded."
    }
  }

  private func reviewUpload() {
    guard inputAdmitted, publication == nil, !uploadUncertain, let revision else { return }
    message = nil
    guard !editsPending else {
      message = "Save the draft before uploading."
      return
    }
    snapshot { bytes in
      guard let bytes, bytes == baseline, originalBytes == savedBytes else {
        message =
          bytes == nil ? "This note could not be edited." : "Save the draft before uploading."
        return
      }
      do {
        uploadReview = try store.reviewDraftUpload(session, revision: revision)
        confirmUpload = true
      } catch {
        message = "The note destination or draft changed. Reopen the draft to check it again."
      }
    }
  }

  private func startUpload(_ confirmed: DraftUploadReview) {
    guard inputAdmitted, publication == nil, !uploadUncertain, uploadReview?.id == confirmed.id
    else { return }
    uploadReview = nil
    uploadID = confirmed.id
    busy = true
    message = nil
    uploadTask = Task {
      defer {
        if uploadID == confirmed.id {
          uploadID = nil
          uploadTask = nil
          busy = false
        }
      }
      do {
        let result = try await store.uploadDraft(confirmed, session: session)
        guard current, uploadID == confirmed.id else { return }
        publication = try? store.draftPublication(session)
        uploadUncertain = publication != nil
        switch result {
        case .uploaded:
          message = "Note uploaded."
        case .occupied:
          message = "A file with this name already exists in the destination."
        case .notSent:
          message = "Upload stopped before sending. The draft is saved on this device."
        case .unknown:
          uploadUncertain = true
          message = "Check the destination before trying this upload again."
        }
      } catch {
        if current && uploadID == confirmed.id {
          message = "The note destination or draft changed. Reopen the draft to check it again."
        }
      }
    }
  }

  private func checkUpload(_ marker: NewNotePublicationMarker) {
    guard current, !busy, publication?.attemptID == marker.attemptID else { return }
    message = nil
    busy = true
    checkingPublication = true
    uploadID = marker.attemptID
    uploadTask = Task {
      defer {
        if uploadID == marker.attemptID {
          uploadID = nil
          uploadTask = nil
          checkingPublication = false
          busy = false
        }
      }
      do {
        let occupied = try await store.reconcileDraftPublication(marker, session: session)
        guard current, uploadID == marker.attemptID else { return }
        publication = nil
        uploadUncertain = false
        message =
          occupied
          ? "A file with this name already exists in the destination." : "Destination checked."
      } catch {
        if current && uploadID == marker.attemptID && !Task.isCancelled {
          message = "The previous upload could not be checked. Try checking the destination again."
        }
      }
    }
  }

  private func snapshot(_ completion: @escaping @MainActor (Data?) -> Void) {
    guard inputAdmitted, let owner, let id = ownerID, let baseline, let originalBytes else {
      return
    }
    nameFocused = false
    busy = true
    let started = owner.requestSnapshot { bytes in
      guard current, ownerID == id else { return }
      busy = false
      guard let bytes, (try? OCNoteImport.validateBytes(bytes)) != nil else {
        recoveryObservationFailed()
        completion(nil)
        return
      }
      checkpoint(bytes == baseline ? originalBytes : bytes)
      completion(bytes)
    }
    if !started {
      busy = false
      recoveryObservationFailed()
      completion(nil)
    }
  }

  private func failEditor(_ failure: LocalizedStringKey, retryable: Bool = true) {
    if baseline != nil { recoveryObservationFailed() }
    ownerID = nil
    owner?.revoke()
    owner = nil
    baseline = nil
    editorFailure = failure
    self.retryable = retryable
    busy = uploadTask != nil
  }

  private func exit() {
    guard !closing else { return }
    closing = true
    clear()
    close()
  }

  private func clear() {
    handoff = nil
    uploadID = nil
    uploadTask?.cancel()
    uploadTask = nil
    uploadReview = nil
    confirmUpload = false
    publication = nil
    checkingPublication = false
    uploadUncertain = false
    ownerID = nil
    owner?.revoke()
    owner = nil
    originalBytes = nil
    savedBytes = Self.emptyNote
    capture = OCNoteCapturedBody()
    recoveryStatus = .idle
    baseline = nil
    revision = nil
    name = ""
    savedName = ""
    nameTooLong = false
    nameFocused = false
    busy = false
    confirmClose = false
    editorFailure = nil
    retryable = false
    message = nil
  }
}
