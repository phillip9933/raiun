import RaiunCore
import SwiftUI

struct SavedItemsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dismiss) private var dismiss
  @State private var records: [SavedShortcut]
  @State private var pendingRemoval: SavedShortcut?
  @State private var removeFailed = false
  let open: (UUID) -> Void
  let remove: (UUID) throws -> [SavedShortcut]

  init(
    records: [SavedShortcut], open: @escaping (UUID) -> Void,
    remove: @escaping (UUID) throws -> [SavedShortcut]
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
            Label("No saved items", systemImage: "bookmark")
          } description: {
            Text("Save a file or folder shortcut from its actions in Files.")
          }
        } else {
          List {
            if removeFailed {
              Text("Could not remove the saved item.")
                .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(records) { item in row(item) }
          }
        }
      }
      .navigationTitle("Saved Items")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
      }
      .alert(item: $pendingRemoval) { item in
        Alert(
          title: Text("Remove saved item?"),
          message: Text("Remove \(item.displayName) from Saved Items."),
          primaryButton: .destructive(Text("Remove")) {
            do {
              records = try remove(item.id)
              removeFailed = false
            } catch { removeFailed = true }
          },
          secondaryButton: .cancel())
      }
    }
    .privacySensitive()
  }

  private func row(_ item: SavedShortcut) -> some View {
    let path = [item.spaceLabel, item.parentPath].compactMap { $0 }
      .filter { !$0.isEmpty }.joined(separator: " / ")
    return Button {
      open(item.id)
    } label: {
      Label {
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: item.displayName)
            .fixedSize(horizontal: false, vertical: true)
          if !path.isEmpty {
            Text(verbatim: path)
              .font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      } icon: {
        Image(systemName: item.isFolder ? "folder" : "doc")
      }
    }
    .swipeActions(allowsFullSwipe: false) {
      Button(role: .destructive) {
        pendingRemoval = item
      } label: {
        Label("Remove saved item", systemImage: "trash")
      }
    }
  }
}
