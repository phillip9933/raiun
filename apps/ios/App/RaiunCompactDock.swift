import SwiftUI

enum RaiunDockAppearance: String, CaseIterable {
  static let storageKey = "compactDockAppearance"
  case opaque, clear, blurred

  var title: LocalizedStringKey {
    switch self {
    case .opaque: "Opaque"
    case .clear: "Clear"
    case .blurred: "Blurred"
    }
  }

  @ViewBuilder func background(surface: Color) -> some View {
    switch self {
    case .opaque:
      surface
    case .clear:
      surface.opacity(0.72)
    case .blurred:
      Rectangle().fill(.regularMaterial).overlay(surface.opacity(0.8))
    }
  }
}

struct RaiunDockAppearanceSettings: View {
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunDockAppearance.storageKey)
  private var stored = RaiunDockAppearance.opaque.rawValue

  var body: some View {
    List {
      ForEach(RaiunDockAppearance.allCases, id: \.self) { appearance in
        Button {
          stored = appearance.rawValue
        } label: {
          HStack {
            Text(appearance.title).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if appearance == (RaiunDockAppearance(rawValue: stored) ?? .opaque) {
              Image(systemName: "checkmark").accessibilityHidden(true)
            }
          }
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(
          appearance == (RaiunDockAppearance(rawValue: stored) ?? .opaque) ? .isSelected : []
        )
        .accessibilityIdentifier("settings.dock-appearance.\(appearance.rawValue)")
      }
    }
    .scrollContentBackground(.hidden)
    .background(theme.canvas)
    .navigationTitle("Dock appearance")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct RaiunCompactDock: View {
  let destinations: [CompactTabDestination]
  let selected: CompactTabDestination?
  let appearance: RaiunDockAppearance
  let select: (CompactTabDestination) -> Void

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    HStack(spacing: 0) {
      ForEach(destinations, id: \.self) { destination in
        item(destination)
      }
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
    .background {
      let shape = RoundedRectangle(cornerRadius: 18)
      (reduceTransparency ? RaiunDockAppearance.opaque : appearance)
        .background(surface: theme.surface)
        .clipShape(shape)
    }
    .overlay {
      RoundedRectangle(cornerRadius: 18).strokeBorder(theme.divider)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("navigation.dock")
  }

  private func item(_ destination: CompactTabDestination) -> some View {
    let isSelected = destination == selected
    return Button {
      select(destination)
    } label: {
      VStack(spacing: 2) {
        Image(systemName: destination.systemImage)
          .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
          .frame(minWidth: 32, minHeight: 23)
          .background(isSelected ? theme.accent.opacity(0.16) : .clear, in: Capsule())
        if !dynamicTypeSize.isAccessibilitySize {
          Text(destination.title).font(.caption2).lineLimit(1)
            .minimumScaleFactor(0.75)
        }
      }
      .frame(maxWidth: .infinity, minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(isSelected ? theme.accent : theme.mutedText)
    .accessibilityLabel(Text(destination.title))
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityIdentifier("navigation.\(destination.rawValue)")
  }
}
