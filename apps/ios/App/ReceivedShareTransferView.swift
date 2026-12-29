import RaiunCore
import SwiftUI
import UniformTypeIdentifiers

struct ReceivedShareTransferView: View {
  enum Operation: Identifiable {
    case upload(UUID, ReceivedShareUploadFolder)
    case save(UUID, ReceivedShareTransferFile)

    var id: UUID {
      switch self {
      case .upload(let id, _), .save(let id, _): id
      }
    }

    var isUpload: Bool {
      if case .upload = self { return true }
      return false
    }
  }

  let operation: Operation
  let context: AccountSearchContext
  let share: ReceivedShare
  let destinationName: String
  let owner: AppLockSceneState.ID
  let admission: AppLockController.Admission
  let onUploaded: @MainActor () -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var phase
  @State private var picker: UUID?
  @State private var staged: Selection?
  @State private var work: Task<Void, Never>?
  @State private var notice: LocalizedStringKey?
  @State private var submittedSelection: String?
  @State private var cleanupFailed = false
  @State private var stopping = false
  @AccessibilityFocusState private var resultFocused: Bool

  private enum Selection {
    case file(UploadPickerCopy, nonce: UUID, uploadName: String)
    case folder(URL)

    var displayName: String {
      switch self {
      case .file(_, _, let name): name
      case .folder(let url): url.lastPathComponent
      }
    }
  }

  private var current: Bool {
    sceneID == owner && phase != .background && store.searchContextIsCurrent(context)
      && store.appLock.accepts(admission) && store.receivedShareTransfersAreAvailable
  }

  private var ready: Bool {
    current && phase == .active && store.receivedSharesAreCurrent(context, in: owner)
      && picker == nil && work == nil && submittedSelection == nil
  }

  var body: some View {
    NavigationStack {
      Form {
        if current && phase == .active {
          review
          if work != nil {
            ProgressView(operation.isUpload ? "Uploading" : "Saving copy…")
          }
          if let notice {
            Text(notice).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("received-share-transfer.result")
              .accessibilityFocused($resultFocused)
              .onAppear { resultFocused = true }
          }
          if cleanupFailed {
            Text("A temporary file could not be removed. Keep Raiun open and retry cleanup.")
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .navigationTitle(operation.isUpload ? "Upload a new copy" : "Save a copy to Files")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(submittedSelection != nil && work == nil ? "Done" : "Cancel") {
            if let work {
              stopping = true
              work.cancel()
            } else {
              dismiss()
            }
          }
          .disabled(stopping && work != nil)
        }
      }
    }
    .privacySensitive()
    .sheet(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } })) {
      if let request = picker {
        RaiunDocumentPicker(
          contentTypes: operation.isUpload ? [.data] : [.folder], asCopy: operation.isUpload,
          accessibilityIdentifier: "received-share-transfer.picker",
          onSelected: { selected($0, request: request) },
          onCancel: { selected([], request: request) })
      }
    }
    .interactiveDismissDisabled(picker != nil || work != nil)
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent {
        invalidate()
        dismiss()
      }
    }
    .onChange(of: phase) { _, next in
      if next != .active { work?.cancel() }
    }
    .onReceive(store.appLock.objectWillChange) { _ in
      if !current {
        invalidate()
        dismiss()
      }
    }
    .onDisappear(perform: invalidate)
  }

  @ViewBuilder private var review: some View {
    switch operation {
    case .upload:
      selectionDetail("Folder", value: destinationName)
      Text("Raiun adds a unique suffix to the filename in this shared folder.")
      if let name = submittedSelection ?? staged?.displayName {
        selectionDetail("Name", value: name)
      }
    case .save(_, let file):
      selectionDetail("Name", value: file.name)
      Text("The copy will be outside Raiun and may sync with the Files provider you choose.")
      if let folder = submittedSelection ?? staged?.displayName {
        selectionDetail("Folder", value: folder)
      }
    }
    if submittedSelection == nil {
      Button(operation.isUpload ? "Choose file" : "Choose folder", systemImage: "folder") {
        guard ready, clearSelection() else { return }
        notice = nil
        picker = UUID()
      }
      .disabled(!ready)
      Button(operation.isUpload ? "Upload" : "Save a copy", action: submit)
        .disabled(!ready || staged == nil)
    }
  }

  private func selectionDetail(_ label: LocalizedStringKey, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.headline)
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private func selected(_ urls: [URL], request: UUID) {
    let canAccept = current && picker == request
    if picker == request { picker = nil }
    if !operation.isUpload {
      if canAccept, urls.count == 1, let url = urls.first, url.isFileURL { staged = .folder(url) }
      return
    }
    // The as-copy picker can complete while the owner scene is inactive. Admit
    // only its app-private copy and defer network work until explicit confirmation.
    for url in urls {
      do {
        let copy = try UploadPickerCopies.shared.accept(url: url, accountID: context.account.id)
        guard canAccept, urls.count == 1 else {
          release(copy)
          continue
        }
        let nonce = UUID()
        do {
          let name = try ReceivedSharesClient.uploadCopyName(
            from: url.lastPathComponent, nonce: nonce)
          staged = .file(copy, nonce: nonce, uploadName: name)
        } catch {
          notice = "Choose a file with a supported name."
          release(copy)
        }
      } catch {
        if canAccept { notice = "The file could not be prepared securely." }
      }
    }
  }

  private func submit() {
    guard ready, let choice = staged, let revision = store.appLock.activeSceneRevision(owner)
    else { return }
    submittedSelection = choice.displayName
    work = Task {
      defer {
        _ = clearSelection()
        work = nil
      }
      do {
        switch (operation, choice) {
        case (.upload(_, let folder), .file(let copy, let nonce, _)):
          try await store.uploadReceivedShareCopy(
            copy, nonce: nonce, to: folder, share: share, context: context, scene: owner,
            revision: revision)
          guard current, phase == .active else { return }
          notice = "A copy was uploaded to the shared folder."
          onUploaded()
        case (.save(_, let file), .folder(let folder)):
          try await store.saveReceivedShareCopy(
            file, share: share, context: context, scene: owner, revision: revision, in: folder)
          guard current, phase == .active else { return }
          notice = "Copy saved to Files."
        default:
          throw ReceivedShareTransferError.changed
        }
      } catch {
        guard current else { return }
        notice = errorMessage(error)
      }
    }
  }

  private func errorMessage(_ error: any Error) -> LocalizedStringKey {
    if let notice = receivedShareTransferNotice(error) { return notice }
    if error is CancellationError { return "Action cancelled." }
    if (error as? FileUploadError) == .destinationOccupied {
      return "A file with this name already exists in the destination."
    }
    switch error as? OCNoteExportError {
    case .destinationExists?:
      return "A file with this name already exists. Choose a different folder."
    case .publishUncertain?, .cleanupFailed?:
      return "A copy may already exist. Check the selected folder before trying again."
    case .exclusivePublishUnavailable?:
      return "This folder does not support creating a copy safely."
    default:
      return operation.isUpload
        ? "The file could not be uploaded to the shared folder."
        : "The shared file could not be saved."
    }
  }

  @discardableResult private func clearSelection() -> Bool {
    defer { staged = nil }
    guard case .file(let copy, _, _) = staged else { return true }
    return release(copy)
  }

  @discardableResult private func release(_ copy: UploadPickerCopy) -> Bool {
    do {
      try UploadPickerCopies.shared.release(copy)
      return true
    } catch {
      store.library.message = UploadPickerError.cleanup.localizedDescription
      cleanupFailed = true
      return false
    }
  }

  private func invalidate() {
    picker = nil
    submittedSelection = nil
    if let work { work.cancel() } else { clearSelection() }
  }
}

func receivedShareTransferNotice(_ error: any Error) -> LocalizedStringKey? {
  switch error as? ReceivedShareTransferError {
  case .permissionDenied?: return "The share no longer allows this action. Refresh Shared with me."
  case .ancestorUnverified?:
    return "Raiun could not verify the folders that contain this shared file."
  case .changed?: return "The shared file changed. Refresh the folder before trying again."
  case .uploadUncertain?:
    return
      "Upload could not be confirmed. Refresh the shared folder and check the filename before trying again."
  case nil: break
  }
  switch error as? CloudError {
  case .http(403)?: return "The share no longer allows this action. Refresh Shared with me."
  case .http(404)?: return "Shared folder access is no longer available. Refresh Shared with me."
  case .http(409)?, .http(412)?:
    return "The shared file changed. Refresh the folder before trying again."
  default: return nil
  }
}
