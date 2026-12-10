import RaiunCore
import SwiftUI

/// Observe the actual admitted Offline projection without caching catalog contents in Files.
struct BrowserClearLocalAction: View {
  @ObservedObject var library: FileLibrary
  let items: [CloudItem]
  let accountID: String?
  let spaceID: String?
  let enabled: Bool
  let select: () -> Void

  var body: some View {
    if let accountID, let spaceID,
      !OfflineDownloadIdentity.matching(
        records: library.offline, items: items, accountID: accountID, spaceID: spaceID
      ).isEmpty
    {
      Button(role: .destructive, action: select) {
        Label("Clear local", systemImage: "trash")
          .fixedSize(horizontal: false, vertical: true)
          .frame(minHeight: 44).contentShape(Rectangle())
      }
      .disabled(!enabled)
      .accessibilityIdentifier("files.selection.clear-local")
    }
  }
}
