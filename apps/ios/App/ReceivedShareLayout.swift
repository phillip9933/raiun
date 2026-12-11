import RaiunCore
import SwiftUI

/// Presentation only; navigation and visibility actions remain in their admitted views.
struct ReceivedShareItems<Item: Identifiable, Row: View>: View {
  let items: [Item]
  let layout: BrowserFileLayout
  var gridIdentifier = "received-shares.grid"
  @ViewBuilder var row: (Item) -> Row
  @Environment(\.dynamicTypeSize) private var textSize
  @Environment(\.raiunTheme) private var theme
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault

  var body: some View {
    if layout == .tiles {
      LazyVGrid(
        columns: textSize.isAccessibilitySize
          ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 150), spacing: 12)],
        alignment: .leading, spacing: 12
      ) {
        ForEach(items) { item in
          row(item)
            .buttonStyle(.plain)
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .background { RaiunFileTileSurface().clipShape(.rect(cornerRadius: 12)) }
        }
      }
      .padding(.vertical, 4)
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
      .accessibilityIdentifier(gridIdentifier)
    } else {
      ForEach(items) { item in
        row(item)
          .listRowBackground(theme.surface)
          .listRowSeparator(showFileRowDividers ? .visible : .hidden)
          .listRowSeparatorTint(theme.divider)
      }
    }
  }
}

struct ReceivedShareLayoutControl: View {
  @Binding var layout: BrowserFileLayout
  let enabled: Bool
  let identifier: String

  var body: some View {
    Button(layout.next.title, systemImage: layout.next.image) { layout = layout.next }
      .labelStyle(.iconOnly)
      .frame(minWidth: 44, minHeight: 44)
      .accessibilityValue(Text(layout.title))
      .accessibilityIdentifier(identifier)
      .disabled(!enabled)
  }
}

struct ReceivedShareRow: View {
  let name: String
  let isFolder: Bool
  var isHidden = false
  var size: Int64? = nil
  let layout: BrowserFileLayout
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    Group {
      if layout == .tiles {
        VStack(alignment: .leading, spacing: 12) {
          title
          Image(systemName: isFolder ? "folder.fill" : "doc.fill")
            .font(.system(size: 40))
            .foregroundStyle(theme.accent)
            .frame(maxWidth: .infinity, minHeight: 58)
            .accessibilityHidden(true)
          details
        }
      } else {
        HStack(alignment: .center, spacing: layout == .condensed ? 10 : 16) {
          Image(systemName: isFolder ? "folder.fill" : "doc.fill")
            .font(.system(size: layout == .condensed ? 20 : 32))
            .foregroundStyle(theme.accent)
            .frame(width: layout == .condensed ? 24 : 40)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: layout == .condensed ? 2 : 4) {
            title
            details
          }
        }
        .frame(minHeight: layout == .condensed ? 44 : 60)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityValue(isFolder ? Text("Folder") : Text("File"))
  }

  private var title: some View {
    Text(verbatim: name).font(.body)
      .foregroundStyle(.primary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var details: some View {
    VStack(alignment: .leading, spacing: 2) {
      if isHidden { Text("Hidden") }
      if !isFolder, let size, size >= 0 {
        Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
      } else if layout == .list {
        if isFolder { Text("Folder") } else { Text("File") }
      }
    }
    .font(.caption)
    .foregroundStyle(theme.mutedText)
    .fixedSize(horizontal: false, vertical: true)
  }
}
