import RaiunCore
import SwiftUI

/// Read-only metadata; the surrounding button retains the existing Space admission action.
struct SpaceLocationLabel: View {
  let space: CloudSpace
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 6) {
        Text(verbatim: space.name).foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
        if let details = space.presentation {
          if let description = details.description {
            Text(verbatim: description).font(.subheadline).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let owner = details.ownerName {
            Text("Owner: \(owner)")
              .font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
          SpaceStorageSummary(details: details)
        }
      }
    } icon: {
      Image(systemName: "externaldrive.badge.icloud").foregroundStyle(theme.accent)
    }
    .padding(.vertical, 4)
  }
}

struct SpaceStorageSummary: View {
  let details: CloudSpacePresentation
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if let used = details.usedBytes {
        Text("\(formatted(used)) used").font(.caption).foregroundStyle(theme.mutedText)
      }
      if let remaining = details.remainingBytes {
        Text("\(formatted(remaining)) available").font(.caption).foregroundStyle(theme.mutedText)
      }
      if let total = details.totalBytes, total > 0, let used = details.usedBytes {
        ProgressView(value: Double(used), total: Double(total))
          .tint(theme.accent)
          .accessibilityLabel("Storage used")
          .accessibilityValue(Text("\(formatted(used)) of \(formatted(total))"))
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func formatted(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
  }
}
