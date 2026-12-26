import SwiftUI
import UIKit

struct RaiunCompactAddButton: View {
  static let size: CGFloat = 56
  static let verticalPadding: CGFloat = 8

  @Environment(\.raiunTheme) private var theme
  let title: LocalizedStringKey
  let identifier: String
  let isEnabled: Bool
  var isExpanded = false
  let action: @MainActor () -> Void

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 16)
    Button(action: action) {
      Label(title, systemImage: isExpanded ? "xmark" : "plus")
        .labelStyle(.iconOnly)
        .font(.system(size: 22, weight: .medium))
        .foregroundStyle(isEnabled ? theme.canvas : theme.mutedText)
        .frame(width: Self.size, height: Self.size)
        .background(isEnabled ? theme.accent : theme.surface, in: shape)
        .contentShape(shape)
    }
    .buttonStyle(.plain)
    .disabled(!isEnabled)
    .accessibilityAddTraits(isExpanded ? .isSelected : [])
    .accessibilityIdentifier(identifier)
    .frame(maxWidth: .infinity, alignment: .trailing)
    .padding(.horizontal, 16)
    .padding(.vertical, Self.verticalPadding)
  }
}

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
      if appearance.drawsDockOutline {
        RoundedRectangle(cornerRadius: 18).strokeBorder(theme.divider)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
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
          .font(.callout.weight(isSelected ? .semibold : .regular))
          .frame(minWidth: 32, minHeight: 23)
          .background(isSelected ? theme.accent.opacity(0.16) : .clear, in: Capsule())
        if !dynamicTypeSize.isAccessibilitySize {
          PreferredSizeNotice(
            text: String(localized: destination.titleResource),
            identifier: "navigation.caption.\(destination.rawValue)", textStyle: .caption2,
            color: UIColor(isSelected ? theme.accent : theme.mutedText), alignment: .center
          )
          .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(isSelected ? theme.accent : theme.mutedText)
    .accessibilityShowsLargeContentViewer {
      Label(destination.title, systemImage: destination.systemImage)
    }
    .accessibilityLabel(Text(destination.title))
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityIdentifier("navigation.\(destination.rawValue)")
  }
}
