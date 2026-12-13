import SwiftUI
import UIKit

enum RaiunSettingsSurfacePolicy {
  static func usesTranslucentSurfaces(
    isCompact: Bool, reduceTransparency: Bool, menuAppearance: String
  ) -> Bool {
    isCompact && !reduceTransparency
      && (RaiunSurfaceFinish(rawValue: menuAppearance) ?? .opaque) != .opaque
  }
}

enum RaiunSettingsSurfaceKind {
  case card, secondary, primary

  var opacity: Double {
    switch self {
    case .card: 0.42
    case .secondary: 0.25
    case .primary: 0.72
    }
  }
}

/// Uses the shared Settings card palette on compact native Form rows.
struct RaiunSettingsRowSurface: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunChromeSurface.menu.storageKey)
  private var menuAppearance = RaiunSurfaceFinish.opaque.rawValue
  let kind: RaiunSettingsSurfaceKind
  var outline = false
  var sectionEdges: Edge.Set = []

  private var isCompact: Bool {
    UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass != .regular
  }

  private var usesTranslucentSurfaces: Bool {
    RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
      isCompact: isCompact, reduceTransparency: reduceTransparency,
      menuAppearance: menuAppearance)
  }

  func body(content: Content) -> some View {
    if outline {
      // The row background covers the system drag handle as well as the toggle.
      // Curve and inset the outer edges so the grouped list's section mask leaves the stroke visible.
      let topRadius: CGFloat = sectionEdges.contains(.top) ? 24 : 10
      let bottomRadius: CGFloat = sectionEdges.contains(.bottom) ? 24 : 10
      let shape = UnevenRoundedRectangle(
        topLeadingRadius: topRadius, bottomLeadingRadius: bottomRadius,
        bottomTrailingRadius: bottomRadius, topTrailingRadius: topRadius)
      content.listRowBackground(
        shape
          .fill(theme.settingsCard.opacity(usesTranslucentSurfaces ? kind.opacity : 1))
          .overlay { shape.strokeBorder(theme.mutedText.opacity(0.72), lineWidth: 1) }
          .padding(.horizontal, 2).padding(.vertical, 2)
          .padding(sectionEdges, 4)
          .allowsHitTesting(false)
          .accessibilityHidden(true))
    } else if isCompact {
      content.listRowBackground(
        theme.settingsCard.opacity(usesTranslucentSurfaces ? kind.opacity : 1))
    } else {
      content
    }
  }
}

extension View {
  func raiunSettingsRowSurface(
    _ kind: RaiunSettingsSurfaceKind = .card, outline: Bool = false,
    sectionEdges: Edge.Set = []
  ) -> some View {
    modifier(RaiunSettingsRowSurface(kind: kind, outline: outline, sectionEdges: sectionEdges))
  }
}

struct RaiunSettingsBackground: View {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunChromeSurface.menu.storageKey)
  private var menuAppearance = RaiunSurfaceFinish.opaque.rawValue

  private var usesTranslucentSurfaces: Bool {
    let isCompact =
      UIDevice.current.userInterfaceIdiom != .pad
      || horizontalSizeClass != .regular
    return RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
      isCompact: isCompact, reduceTransparency: reduceTransparency,
      menuAppearance: menuAppearance)
  }

  var body: some View {
    if usesTranslucentSurfaces {
      RaiunMenuBackground()
    } else {
      theme.canvas
    }
  }
}
