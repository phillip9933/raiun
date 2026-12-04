import RaiunCore
import SwiftUI

struct TrashPurgeSelection: Identifiable {
  let id = UUID()
  let context: TrashContext
  let listing: TrashListing
  let entry: TrashEntry
}

@MainActor
struct TrashPurgeConfirmation: View {
  let selection: TrashPurgeSelection
  let available: Bool
  let confirm: () -> Void
  let cancel: () -> Void

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text(
            "This permanently deletes the selected item from Deleted files. It cannot be restored."
          )
          .font(.body).fixedSize(horizontal: false, vertical: true)
          Text(
            selection.entry.isFolder
              ? "Every item inside this folder and all retained revisions will also be permanently deleted."
              : "All retained revisions of this deleted file will also be permanently deleted."
          ).font(.body).fixedSize(horizontal: false, vertical: true)
          field("Account", selection.context.session.account.displayName)
          field("Account ID", selection.context.session.account.id)
          field("Server", selection.context.session.account.server.absoluteString)
          field("Space", selection.listing.space.name)
          field("Space ID", selection.listing.space.id)
          field("Name", selection.entry.name)
          field("Kind", selection.entry.isFolder ? "Folder" : "File")
          field("Deleted item ID", selection.entry.id)
          field("Original location", selection.entry.originalPath ?? "Original location unknown")
        }.frame(maxWidth: .infinity, alignment: .leading).padding()
      }
      .navigationTitle("Delete permanently?").navigationBarTitleDisplayMode(.inline)
      .safeAreaInset(edge: .bottom) {
        VStack(spacing: 8) {
          Button(role: .destructive, action: confirm) {
            Label("Delete permanently", systemImage: "trash")
              .font(.body).fixedSize(horizontal: false, vertical: true)
              .foregroundStyle(Color(uiColor: available ? .label : .secondaryLabel))
              .frame(maxWidth: .infinity, minHeight: 48)
          }.buttonStyle(.bordered).tint(Color(uiColor: .label)).disabled(!available)
            .accessibilityIdentifier("trash.purge-confirm")
          Button(role: .cancel, action: cancel) {
            Text("Cancel").font(.body).fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 48)
          }.buttonStyle(.bordered).accessibilityIdentifier("trash.purge-cancel")
        }.padding().background(.bar)
      }
    }
  }

  private func field(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: title).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      Text(verbatim: value).font(.body).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(Text(verbatim: "\(title): \(value)"))
    }
  }
}
