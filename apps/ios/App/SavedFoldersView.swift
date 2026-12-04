import RaiunCore
import SwiftUI

struct SavedFoldersView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var records: [SavedFolderShortcut]
  @State private var pendingRemoval: SavedFolderShortcut?
  @State private var removeFailed = false
  let open: (UUID) -> Void
  let remove: (UUID) throws -> [SavedFolderShortcut]

  init(
    records: [SavedFolderShortcut], open: @escaping (UUID) -> Void,
    remove: @escaping (UUID) throws -> [SavedFolderShortcut]
  ) {
    _records = State(initialValue: records)
    self.open = open
    self.remove = remove
  }

  var body: some View {
    NavigationStack {
      Group {
        if records.isEmpty {
          ContentUnavailableView {
            Label("No saved folders", systemImage: "folder")
          } description: {
            Text("Save a folder from its actions in Files.")
          }
        } else {
          List {
            if removeFailed {
              Text("Could not remove the saved folder.")
                .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(records) { folder in row(folder) }
          }
        }
      }
      .navigationTitle("Saved Folders")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
      }
      .alert(item: $pendingRemoval) { folder in
        Alert(
          title: Text("Remove saved folder?"),
          message: Text("Remove \(folder.displayName) from Saved Folders."),
          primaryButton: .destructive(Text("Remove")) {
            do {
              records = try remove(folder.id)
              removeFailed = false
            } catch { removeFailed = true }
          },
          secondaryButton: .cancel())
      }
    }
    .privacySensitive()
  }

  private func row(_ folder: SavedFolderShortcut) -> some View {
    let path = [folder.spaceLabel, folder.parentPath].compactMap { $0 }
      .filter { !$0.isEmpty }.joined(separator: " / ")
    return Button {
      open(folder.id)
    } label: {
      Label {
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: folder.displayName)
            .fixedSize(horizontal: false, vertical: true)
          if !path.isEmpty {
            Text(verbatim: path)
              .font(.caption).foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      } icon: {
        Image(systemName: "folder")
      }
    }
    .swipeActions(allowsFullSwipe: false) {
      Button(role: .destructive) {
        pendingRemoval = folder
      } label: {
        Label("Remove saved folder", systemImage: "trash")
      }
    }
  }
}
