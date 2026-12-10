import SwiftUI

@MainActor
struct ExistingNoteCopyFolderPicker: View {
  let root: ExistingNoteCopyDestination
  let isCurrent: @MainActor () -> Bool
  let loadFolders:
    @MainActor (ExistingNoteCopyDestination) async throws -> [ExistingNoteCopyDestination]
  let chooseFolder: @MainActor (ExistingNoteCopyDestination, String) -> Void

  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var descendants: [ExistingNoteCopyDestination] = []
  @State private var children: [ExistingNoteCopyDestination] = []
  @State private var loadedFolderID: UUID?
  @State private var failedFolderID: UUID?
  @State private var refresh = UUID()

  private var current: Bool { scenePhase == .active && isCurrent() }
  private var folder: ExistingNoteCopyDestination { descendants.last ?? root }
  private var path: String {
    if descendants.isEmpty { return root.folder.folderName }
    return descendants.map(\.folder.folderName).joined(separator: " / ")
  }

  var body: some View {
    let shownFolder = folder
    NavigationStack {
      Form {
        if current { folderSections(shownFolder) }
      }
      .navigationTitle("Choose folder")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
            .accessibilityIdentifier("cloud-note-copy.cancel-folder")
        }
      }
      .task(id: FolderRequest(folderID: shownFolder.id, refresh: refresh, active: current)) {
        await listChildren(of: shownFolder)
      }
      .onChange(of: current) { _, active in
        if !active { dismiss() }
      }
    }
    .privacySensitive()
  }

  @ViewBuilder
  private func folderSections(_ shownFolder: ExistingNoteCopyDestination) -> some View {
    Group {
      Section("Folder") {
        Text(verbatim: path)
        if !descendants.isEmpty {
          Button("Up one folder", systemImage: "arrow.up") { descendants.removeLast() }
        }
      }
      Section("Browse folders") {
        if loadedFolderID == shownFolder.id {
          ForEach(children) { child in
            Button {
              descendants.append(child)
            } label: {
              Label(child.folder.folderName, systemImage: "folder")
            }
          }
          if children.isEmpty { Text("No ordinary child folders. You can use this folder.") }
        } else if failedFolderID == shownFolder.id {
          Text("This folder could not be verified for a draft.")
          Button("Retry") { refresh = UUID() }
        } else {
          ProgressView("Loading folders…")
        }
      }
      Section {
        Button("Use this folder") {
          guard current, folder.id == shownFolder.id, loadedFolderID == shownFolder.id
          else { return }
          chooseFolder(shownFolder, path)
          dismiss()
        }
        .disabled(loadedFolderID != shownFolder.id)
        .accessibilityIdentifier("cloud-note-copy.use-folder")
      }
    }
  }

  private struct FolderRequest: Equatable {
    let folderID: UUID
    let refresh: UUID
    let active: Bool
  }

  private func listChildren(of target: ExistingNoteCopyDestination) async {
    guard !Task.isCancelled, current, folder.id == target.id else { return }
    loadedFolderID = nil
    failedFolderID = nil
    children = []
    do {
      let items = try await loadFolders(target)
      try Task.checkCancellation()
      guard current, folder.id == target.id else { return }
      children = items
      loadedFolderID = target.id
    } catch {
      guard !Task.isCancelled, current, folder.id == target.id else { return }
      failedFolderID = target.id
    }
  }
}
