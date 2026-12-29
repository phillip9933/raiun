import Combine
import Foundation
import RaiunCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct UploadDestination: Identifiable, Sendable {
  let id = UUID()
  let account: SavedAccount
  let space: CloudSpace
  let folder: URL?
  let folderItemID: String?
  let generation: UUID
}

enum UploadPickerUITestMode {
  static var enabled: Bool {
    #if DEBUG
      // DEV-LIMIT(IOS-008): Only opens the real picker; fixture uploads stay disabled.
      ProcessInfo.processInfo.arguments.contains("--ui-testing")
        && ProcessInfo.processInfo.arguments.contains("--ui-upload-picker-test")
    #else
      false
    #endif
  }

  static func record(_ milestone: StaticString) {
    #if DEBUG
      if enabled { NSLog("RAIUN_UI_UPLOAD_REVIEW %@", String(describing: milestone)) }
    #endif
  }
}

struct UploadItemView: View {
  @Environment(\.raiunTheme) private var theme
  let destination: UploadDestination
  let usesFullScreenPicker: Bool
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @StateObject private var selection = UploadSelection()
  @ObservedObject private var copies = UploadPickerCopies.shared
  @State private var pickerRequest: PickerRequest?
  @State private var name = ""
  @State private var conflict: PickerUploadReview?

  private struct PickerRequest: Identifiable {
    let id = UUID()
  }

  private var checking: Task<Void, Never>? { selection.checking }

  private var usesDirectPicker: Bool {
    if #available(iOS 19, *) { return false }
    return usesFullScreenPicker
  }

  private var contextAvailable: Bool {
    store.contentIsReady && store.contextGeneration == destination.generation
      && !store.recoveryRequired && !store.recoveryInProgress
      && store.selectedAccount == destination.account
      && store.accounts.contains(destination.account) && store.selectedSpace == destination.space
      && store.folder == destination.folder
  }

  private var validationMessage: String? {
    guard contextAvailable else { return "This destination changed. Cancel and open Upload again." }
    guard selection.copy != nil else { return nil }
    do {
      _ = try store.makeClient(destination.account).childURL(
        name: name, parent: destination.folder ?? destination.space.davRoot, in: destination.space)
      return nil
    } catch let error as CloudError {
      return error.localizedDescription
    } catch {
      return "Enter a valid file name."
    }
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          detail("Account", value: destination.account.displayName)
          detail(
            "Server",
            value: destination.account.server.host ?? destination.account.server.absoluteString)
          detail("Space", value: destination.space.name)
          detail("Folder", value: folderName)
        } header: {
          Text("Destination").foregroundStyle(theme.mutedText)
        }
        Section {
          if let copy = selection.copy {
            Text(copy.url.lastPathComponent)
            Text(ByteCountFormatter.string(fromByteCount: copy.size, countStyle: .file))
              .font(.caption).foregroundStyle(theme.mutedText)
          }
          Button(
            selection.copy == nil ? "Choose file" : "Choose another file",
            systemImage: "doc.badge.plus"
          ) { openPicker() }
          .disabled(
            !contextAvailable || store.loading
              || checking != nil || conflict != nil || pickerRequest != nil
              || (store.isUITest && !UploadPickerUITestMode.enabled) || selection.closed
          )
          .accessibilityIdentifier("upload.choose")
        } header: {
          Text("File").foregroundStyle(theme.mutedText)
        }
        if selection.copy != nil {
          Section {
            TextField("File name", text: $name)
              .textInputAutocapitalization(.never).autocorrectionDisabled()
              .disabled(checking != nil || conflict != nil)
              .accessibilityIdentifier("upload.name")
          } header: {
            Text("File name").foregroundStyle(theme.mutedText)
          }
        }
        Section {
          Text(
            "Keep Raiun open while the file is prepared and uploaded. Follow progress or cancel in Transfers."
          )
        }
        if checking != nil {
          Section { ProgressView("Checking the destination…") }
        }
        if let alternate = conflict?.alternateName {
          Section {
            Text("A file with this name already exists. Upload your copy with the name below?")
            Text(verbatim: alternate)
              .accessibilityIdentifier("upload.alternate-name")
            Button("Choose another name") {
              conflict = nil
              selection.message = nil
            }
            .disabled(checking != nil)
          } header: {
            Text("File already exists").foregroundStyle(theme.mutedText)
          }
        }
        if let message = selection.message ?? validationMessage {
          Section { Label(message, systemImage: "exclamationmark.triangle") }
        }
        if copies.failedCount > 0 {
          Section {
            Text("A temporary copy still needs cleanup. Your original file is not removed.")
            Button("Retry cleanup") {
              do {
                try copies.retryFailed()
                selection.message = nil
              } catch {
                selection.message = UploadPickerError.cleanup.localizedDescription
              }
            }
          } header: {
            Text("Temporary file cleanup").foregroundStyle(theme.mutedText)
          }
        }
      }
      .navigationTitle("Upload file")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) {
            close()
          }
          .accessibilityIdentifier("upload.cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(action: submit) {
            if conflict == nil {
              Text("Upload")
            } else {
              Text("Keep Both")
            }
          }
          .disabled(
            selection.copy == nil || selection.closed || validationMessage != nil || store.loading
              || store.isUITest || checking != nil || scenePhase != .active
          )
          .accessibilityIdentifier(conflict == nil ? "upload.submit" : "upload.keep-both")
        }
      }
      // Explicit Cancel releases the owned copy before dismissing this confirmation.
      .interactiveDismissDisabled()
      .onChange(of: contextAvailable) { _, available in
        if !available { close() }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active, checking != nil || conflict != nil { close() }
      }
    }
    .background {
      let reviewSelection = selection
      let library = store.library
      UploadReviewLifetime {
        UploadPickerUITestMode.record("review-dismantled")
        if !reviewSelection.abandon() {
          library.message = UploadPickerError.cleanup.localizedDescription
        }
      }
      if usesDirectPicker {
        LocalPreviewAnchor(host: reviewSelection.pickerHost)
          .frame(width: 0, height: 0)
          .accessibilityHidden(true)
          .allowsHitTesting(false)
      }
    }
    // A partial picker sheet can leave the admitted root short of the window's bounds.
    .sheet(item: usesFullScreenPicker ? .constant(nil) : $pickerRequest, content: documentPicker)
    .fullScreenCover(
      item: usesFullScreenPicker && !usesDirectPicker ? $pickerRequest : .constant(nil),
      content: documentPicker)
  }

  private func openPicker() {
    guard pickerRequest == nil, selection.releaseSelection() else { return }
    let request = PickerRequest()
    if usesDirectPicker {
      presentDirectPicker(request)
    } else {
      pickerRequest = request
    }
  }

  private func presentDirectPicker(_ request: PickerRequest) {
    let reviewSelection = selection
    let host = reviewSelection.pickerHost
    guard scenePhase == .active, contextAvailable, !reviewSelection.closed,
      let sceneID, let revision = store.appLock.ownerSceneRevision(sceneID),
      let admission = try? store.appLock.captureAdmission(),
      let presenter = host.resolvedPresenter(), let anchor = host.controller,
      let window = anchor.viewIfLoaded?.window, let scene = window.windowScene,
      let root = window.rootViewController, scene.activationState == .foregroundActive,
      !window.isHidden, window.isUserInteractionEnabled, presenter.presentedViewController == nil,
      presenter.transitionCoordinator == nil
    else {
      reviewSelection.message = String(localized: "Could not open Files. Try again.")
      return
    }
    // iOS 18 can attach a SwiftUI-hosted picker without showing its remote Files interface.
    let picker = UploadNativeDocumentPicker(forOpeningContentTypes: [.data], asCopy: true)
    picker.allowsMultipleSelection = false
    picker.modalPresentationStyle = .fullScreen
    let delegate = RaiunDocumentPicker.Coordinator {
      [weak presenter, weak anchor, weak window, weak scene, weak root, weak picker] urls in
      let ownerIsCurrent: Bool
      if let presenter, let anchor, let window, let scene, let root, let picker {
        ownerIsCurrent =
          host.controller === anchor && window.windowScene === scene
          && window.rootViewController === root && !window.isHidden
          && scene.activationState == .foregroundActive
          && presenter.presentingViewController != nil
          && (presenter.presentedViewController == nil
            || presenter.presentedViewController === picker)
          && presenter.viewIfLoaded.map { anchor.viewIfLoaded?.isDescendant(of: $0) == true }
            == true
          && store.appLock.ownerSceneRevision(sceneID) == revision
          && store.appLock.accepts(admission)
      } else {
        ownerIsCurrent = false
      }
      finishPicker(request, urls: urls, selection: reviewSelection, ownerIsCurrent: ownerIsCurrent)
    } onCancel: {
      if !reviewSelection.closed, pickerRequest?.id == request.id { pickerRequest = nil }
    }
    picker.retainedDelegate = delegate
    picker.delegate = delegate
    pickerRequest = request
    UploadPickerUITestMode.record("direct-picker-present-requested")
    presenter.present(picker, animated: true)
    DispatchQueue.main.async { [weak presenter, weak picker] in
      guard !reviewSelection.closed, pickerRequest?.id == request.id,
        picker?.presentingViewController == nil,
        picker == nil || presenter?.presentedViewController !== picker
      else { return }
      pickerRequest = nil
      reviewSelection.message = String(localized: "Could not open Files. Try again.")
    }
  }

  private func documentPicker(_ request: PickerRequest) -> RaiunDocumentPicker {
    RaiunDocumentPicker { urls in
      finishPicker(request, urls: urls, selection: selection, ownerIsCurrent: true)
    } onCancel: {
      if pickerRequest?.id == request.id { pickerRequest = nil }
    }
  }

  private func finishPicker(
    _ request: PickerRequest, urls: [URL], selection: UploadSelection, ownerIsCurrent: Bool
  ) {
    let isCurrent = !selection.closed && pickerRequest?.id == request.id
    if isCurrent { pickerRequest = nil }
    let admitted = isCurrent && ownerIsCurrent && contextAvailable
    selection.receive(urls, accountID: destination.account.id, admitted: admitted)
    if admitted, let copy = selection.copy { name = copy.url.lastPathComponent }
    if let message = selection.message,
      selection.closed || !admitted || copies.failedCount > 0
    {
      store.library.message = message
    }
  }

  private func detail(_ title: String, value: String) -> some View {
    LabeledContent(title) { Text(value).foregroundStyle(theme.mutedText) }
  }

  private var folderName: String {
    guard let folder = destination.folder, folder != destination.space.davRoot else {
      return destination.space.name
    }
    return folder.lastPathComponent
  }

  private func submit() {
    guard contextAvailable, !selection.closed, validationMessage == nil, checking == nil,
      let copy = selection.copy
    else { return }
    let requestedName = name
    let confirmedReview = conflict
    selection.message = nil
    selection.checking = Task { @MainActor in
      defer { selection.checking = nil }
      do {
        if let confirmedReview {
          try await enqueue(review: confirmedReview, keepBoth: true)
        } else {
          let review = try await store.reviewPickerUpload(
            copy, name: requestedName, destination: destination, ownerScene: sceneID)
          guard !Task.isCancelled, !selection.closed, selection.copy?.id == copy.id else { return }
          if review.alternateName != nil {
            conflict = review
          } else {
            try await enqueue(review: review, keepBoth: false)
          }
        }
      } catch {
        guard !Task.isCancelled, !selection.closed else { return }
        reportUploadError(error)
      }
    }
  }

  private func enqueue(review: PickerUploadReview, keepBoth: Bool) async throws {
    guard contextAvailable, !selection.closed, scenePhase == .active, let copy = selection.copy
    else { throw CancellationError() }
    try await store.upload(copy, review: review, keepBoth: keepBoth) {
      selection.handedOff = true
      selection.copy = nil
      dismiss()
    }
  }

  private func reportUploadError(_ error: any Error) {
    switch error {
    case let problem as CloudError: selection.message = problem.localizedDescription
    case let problem as UploadPickerError: selection.message = problem.localizedDescription
    case let problem as FileUploadError:
      selection.message =
        problem == .destinationOccupied
        ? String(localized: "A file with this name already exists in the destination.")
        : problem.localizedDescription
    case let problem as UploadAdmissionError: selection.message = problem.localizedDescription
    case let problem as WiFiRouteNetwork.SetupError
    where problem == .pairedWritesUnavailable:
      selection.message = problem.localizedDescription
    case is CancellationError:
      conflict = nil
      selection.message = String(localized: "The destination check was cancelled.")
    default:
      selection.message = String(
        localized: "The upload could not be queued. Check the destination and your sign-in.")
    }
  }

  private func close() {
    UploadPickerUITestMode.record("close-started")
    conflict = nil
    if selection.abandon() {
      UploadPickerUITestMode.record("dismiss-requested")
      dismiss()
    } else {
      store.library.message = UploadPickerError.cleanup.localizedDescription
    }
  }
}

/// Covering the review can hide it without removing its SwiftUI subtree.
private struct UploadReviewLifetime: UIViewControllerRepresentable {
  let retire: @MainActor () -> Void

  func makeCoordinator() -> @MainActor () -> Void { retire }

  func makeUIViewController(context: Context) -> UIViewController {
    let controller = UIViewController()
    controller.view.backgroundColor = .clear
    controller.view.isUserInteractionEnabled = false
    return controller
  }

  func updateUIViewController(_ controller: UIViewController, context: Context) {}

  static func dismantleUIViewController(
    _ controller: UIViewController, coordinator: @MainActor () -> Void
  ) {
    coordinator()
  }
}

@MainActor
private final class UploadSelection: ObservableObject {
  let pickerHost = LocalPreviewPresentationHost()
  @Published var copy: UploadPickerCopy?
  @Published var message: String?
  @Published var closed = false
  @Published var checking: Task<Void, Never>?
  var handedOff = false

  func receive(_ urls: [URL], accountID: String, admitted: Bool) {
    guard urls.count == 1, !closed, admitted else {
      // Even a late or unexpected callback represents only asCopy picker results.
      // Register each exact private copy before disposing of it; never enqueue.
      for url in urls {
        do {
          let result = try UploadPickerCopies.shared.accept(url: url, accountID: accountID)
          try UploadPickerCopies.shared.release(result)
        } catch {
          message =
            (error as? UploadPickerError)?.localizedDescription
            ?? UploadPickerError.cleanup.localizedDescription
        }
      }
      if !closed { message = message ?? "Choose one file for an active destination." }
      return
    }
    do {
      copy = try UploadPickerCopies.shared.accept(url: urls[0], accountID: accountID)
      message = nil
    } catch {
      message =
        (error as? UploadPickerError)?.localizedDescription
        ?? UploadPickerError.storage.localizedDescription
    }
  }

  func releaseSelection() -> Bool {
    guard !handedOff, let copy else { return true }
    do {
      try UploadPickerCopies.shared.release(copy)
      self.copy = nil
      return true
    } catch {
      message =
        (error as? UploadPickerError)?.localizedDescription
        ?? UploadPickerError.cleanup.localizedDescription
      return false
    }
  }

  func abandon() -> Bool {
    // The review lifetime also calls this during teardown after explicit Cancel.
    if !closed {
      checking?.cancel()
      closed = true
    }
    return releaseSelection()
  }
}

private final class UploadNativeDocumentPicker: UIDocumentPickerViewController {
  var retainedDelegate: RaiunDocumentPicker.Coordinator?

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    viewIfLoaded?.accessibilityIdentifier = "upload.document-picker"
    UploadPickerUITestMode.record("direct-picker-appeared")
  }
}

struct RaiunDocumentPicker: UIViewControllerRepresentable {
  var contentTypes: [UTType] = [.data]
  var asCopy = true
  var accessibilityIdentifier = "upload.document-picker"
  let onSelected: @MainActor ([URL]) -> Void
  let onCancel: @MainActor () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(onSelected: onSelected, onCancel: onCancel) }
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(
      forOpeningContentTypes: contentTypes, asCopy: asCopy)
    picker.view.accessibilityIdentifier = accessibilityIdentifier
    picker.allowsMultipleSelection = false
    picker.delegate = context.coordinator
    return picker
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

  @MainActor
  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let onSelected: @MainActor ([URL]) -> Void
    let onCancel: @MainActor () -> Void
    init(
      onSelected: @escaping @MainActor ([URL]) -> Void, onCancel: @escaping @MainActor () -> Void
    ) {
      self.onSelected = onSelected
      self.onCancel = onCancel
    }
    func documentPicker(
      _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) {
      onSelected(urls)
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onCancel() }
  }
}
