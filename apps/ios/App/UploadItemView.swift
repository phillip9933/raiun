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
}

struct UploadItemView: View {
  let destination: UploadDestination
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @StateObject private var selection = UploadSelection()
  @ObservedObject private var copies = UploadPickerCopies.shared
  @State private var pickerPresented = false
  @State private var name = ""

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
          Text("Destination").foregroundStyle(RaiunTheme.mutedText)
        }
        Section {
          if let copy = selection.copy {
            Text(copy.url.lastPathComponent)
            Text(ByteCountFormatter.string(fromByteCount: copy.size, countStyle: .file))
              .font(.caption).foregroundStyle(RaiunTheme.mutedText)
          }
          Button(
            selection.copy == nil ? "Choose file" : "Choose another file",
            systemImage: "doc.badge.plus"
          ) {
            guard selection.releaseSelection() else { return }
            pickerPresented = true
          }
          .disabled(
            !contextAvailable || store.loading
              || (store.isUITest && !UploadPickerUITestMode.enabled) || selection.closed
          )
          .accessibilityIdentifier("upload.choose")
        } header: {
          Text("File").foregroundStyle(RaiunTheme.mutedText)
        }
        if selection.copy != nil {
          Section {
            TextField("File name", text: $name)
              .textInputAutocapitalization(.never).autocorrectionDisabled()
              .accessibilityIdentifier("upload.name")
          } header: {
            Text("File name").foregroundStyle(RaiunTheme.mutedText)
          }
        }
        Section {
          Text(
            "Keep Raiun open while the file is prepared and uploaded. Follow progress or cancel in Transfers."
          )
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
            Text("Temporary file cleanup").foregroundStyle(RaiunTheme.mutedText)
          }
        }
      }
      .navigationTitle("Upload file")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) {
            if selection.abandon() { dismiss() }
          }
          .accessibilityIdentifier("upload.cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Upload") { enqueue() }
            .disabled(
              selection.copy == nil || selection.closed || validationMessage != nil || store.loading
                || store.isUITest
            )
            .accessibilityIdentifier("upload.submit")
        }
      }
      // Explicit Cancel releases the owned copy before dismissing this confirmation.
      .interactiveDismissDisabled()
      .sheet(isPresented: $pickerPresented) {
        UploadDocumentPicker { urls in
          pickerPresented = false
          selection.receive(urls, accountID: destination.account.id, admitted: contextAvailable)
          if let copy = selection.copy { name = copy.url.lastPathComponent }
          if let message = selection.message,
            selection.closed || !contextAvailable || copies.failedCount > 0
          {
            store.library.message = message
          }
        } onCancel: {
          pickerPresented = false
        }
      }
      .onChange(of: contextAvailable) { _, available in
        if !available {
          if selection.abandon() {
            dismiss()
          } else {
            store.library.message = UploadPickerError.cleanup.localizedDescription
          }
        }
      }
      .onDisappear {
        if !selection.abandon() {
          store.library.message = UploadPickerError.cleanup.localizedDescription
        }
      }
    }
  }

  private func detail(_ title: String, value: String) -> some View {
    LabeledContent(title) { Text(value).foregroundStyle(RaiunTheme.mutedText) }
  }

  private var folderName: String {
    guard let folder = destination.folder, folder != destination.space.davRoot else {
      return destination.space.name
    }
    return folder.lastPathComponent
  }

  private func enqueue() {
    guard contextAvailable, !selection.closed, validationMessage == nil, let copy = selection.copy
    else { return }
    do {
      try store.upload(
        source: copy.url, name: name, destination: destination, ownerScene: sceneID
      ) {
        try UploadPickerCopies.shared.release(copy)
      }
      selection.handedOff = true
      selection.copy = nil
      dismiss()
    } catch let error as CloudError {
      selection.message = error.localizedDescription
    } catch {
      selection.message = "The upload could not be queued. Check the destination and your sign-in."
    }
  }
}

@MainActor
private final class UploadSelection: ObservableObject {
  @Published var copy: UploadPickerCopy?
  @Published var message: String?
  @Published var closed = false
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
    closed = true
    return releaseSelection()
  }
}

private struct UploadDocumentPicker: UIViewControllerRepresentable {
  let onSelected: @MainActor ([URL]) -> Void
  let onCancel: @MainActor () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(onSelected: onSelected, onCancel: onCancel) }
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
    picker.view.accessibilityIdentifier = "upload.document-picker"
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
