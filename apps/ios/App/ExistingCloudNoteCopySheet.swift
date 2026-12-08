import RaiunCore
import SwiftUI

@MainActor
struct ExistingCloudNoteCopySheet: View {
  let session: ExistingCloudNoteSession
  let snapshot: CloudNoteCopySnapshot

  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var basename = ""
  @State private var attempted = false
  @State private var work: Task<Void, Never>?
  @State private var message: LocalizedStringKey?
  @FocusState private var nameFocused: Bool

  private var current: Bool {
    scenePhase == .active && store.existingNoteEditorIsCurrent(session)
  }

  private var filename: String? {
    try? NewTextDraftStore.noteCopyFilename(
      basename, differentFrom: session.selection.target.item.name)
  }

  var body: some View {
    NavigationStack {
      Form {
        if current, let destination = store.folderDestination() {
          TextDraftOriginSection(
            account: destination.session.account.displayName,
            server: destination.session.account.server,
            space: destination.space.name, folder: destination.folderName)
          Section("Name") {
            TextField("File name", text: $basename)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .focused($nameFocused)
              .disabled(attempted)
              .accessibilityIdentifier("cloud-note-copy.name")
            if let filename {
              Text(verbatim: filename)
                .accessibilityIdentifier("cloud-note-copy.filename")
            } else if !basename.isEmpty {
              Text("Enter a different file name.")
                .accessibilityIdentifier("cloud-note-copy.invalid-name")
            }
          }
          Section {
            if let work {
              Button("Stop upload", role: .cancel) { work.cancel() }
            } else if !attempted {
              Button("Save a copy") { save(to: destination) }
                .disabled(filename == nil)
                .accessibilityIdentifier("cloud-note-copy.submit")
            }
            if let message {
              Text(message).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cloud-note-copy.status")
            }
          }
        }
      }
      .navigationTitle("Save as")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(attempted ? "Close" : "Cancel", role: .cancel) { dismiss() }
            .disabled(work != nil)
        }
      }
    }
    .privacySensitive()
    .interactiveDismissDisabled(work != nil)
    .onChange(of: current, initial: true) { _, isCurrent in
      if !isCurrent {
        work?.cancel()
        dismiss()
      }
    }
    .onDisappear { work?.cancel() }
  }

  private func save(to destination: OrdinaryFolderDestination) {
    guard current, !attempted, filename != nil else { return }
    attempted = true
    nameFocused = false
    let name = basename
    work = Task {
      defer { work = nil }
      do {
        let result = try await store.saveExistingNoteCopy(
          snapshot, basename: name, destination: destination, ownerScene: sceneID, session: session)
        guard current else { return }
        switch result {
        case .uploaded:
          message = "Copy saved to server."
        case .occupied:
          message = "A file with this name already exists in the destination."
        case .notSent:
          message = "Upload stopped before sending. The draft is saved on this device."
        case .unknown:
          message = "Check the destination before trying this upload again."
        }
      } catch {
        guard current else { return }
        if error as? NewTextDraftError == .invalidFilename {
          attempted = false
          message = "Enter a different file name."
        } else {
          message = "The copy could not be prepared."
        }
      }
    }
  }
}
