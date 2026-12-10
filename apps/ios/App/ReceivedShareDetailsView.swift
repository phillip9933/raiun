import SwiftUI

struct ReceivedShareDetailsView: View {
  let name: String
  let isFolder: Bool
  let size: Int64?

  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(verbatim: name)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
          LabeledContent("File type") {
            Text(isFolder ? "Folder" : "File")
          }
          LabeledContent("Size") {
            if let size, size >= 0 {
              Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            } else {
              Text("Size unavailable")
            }
          }
        }
      }
      .listStyle(.insetGrouped)
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .privacySensitive()
      .navigationTitle("Details")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Close") { dismiss() }
            .frame(minWidth: 44, minHeight: 44)
        }
      }
    }
    .privacySensitive()
  }
}
