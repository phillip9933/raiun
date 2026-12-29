import RaiunCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SavedItemsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dismiss) private var dismiss
  @State private var records: [SavedShortcut]
  @State private var pendingRemoval: SavedShortcut?
  @State private var removeFailed = false
  @State private var codeCopied: Bool?
  let open: (UUID) -> Void
  let remove: (UUID) throws -> [SavedShortcut]
  let shortcutCode: (UUID) throws -> String

  init(
    records: [SavedShortcut], open: @escaping (UUID) -> Void,
    remove: @escaping (UUID) throws -> [SavedShortcut],
    shortcutCode: @escaping (UUID) throws -> String
  ) {
    _records = State(initialValue: records)
    self.open = open
    self.remove = remove
    self.shortcutCode = shortcutCode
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
            Section {
              ForEach(records) { item in row(item) }
            } footer: {
              VStack(alignment: .leading, spacing: 4) {
                if let codeCopied {
                  Text(codeCopied ? "Shortcut code copied." : "Could not copy the shortcut code.")
                }
                Text(
                  "In Shortcuts, add Raiun’s Open Saved Item action, paste the code, then choose Add to Home Screen."
                )
              }
              .fixedSize(horizontal: false, vertical: true)
            }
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
    return HStack {
      Button {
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
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      Button {
        copyCode(for: item)
      } label: {
        Image(systemName: "doc.on.doc")
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Copy shortcut code")
      .accessibilityHint(Text(verbatim: item.displayName))
    }
    .swipeActions(allowsFullSwipe: false) {
      Button(role: .destructive) {
        pendingRemoval = item
      } label: {
        Label("Remove saved item", systemImage: "trash")
      }
    }
  }

  private func copyCode(for item: SavedShortcut) {
    do {
      let code = try shortcutCode(item.id)
      UIPasteboard.general.setItems(
        [[UTType.plainText.identifier: code]],
        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
      codeCopied = true
    } catch {
      codeCopied = false
    }
  }
}
