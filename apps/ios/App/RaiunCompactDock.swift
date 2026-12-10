import SwiftUI

struct RaiunCompactDock: View {
  let destinations: [CompactTabDestination]
  let selected: CompactTabDestination?
  let appearance: RaiunSurfaceFinish
  let select: (CompactTabDestination) -> Void

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.raiunTheme) private var theme

  var body: some View {
    HStack(spacing: 0) {
      ForEach(destinations, id: \.self) { destination in
        item(destination)
      }
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 2)
    .contentShape(.interaction, Rectangle())
    .background {
      let shape = RoundedRectangle(cornerRadius: 18)
      RaiunChromeBackground(finish: appearance).clipShape(shape)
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
