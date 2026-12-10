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

/// Applies translucency to actual Form rows while keeping strong defaults elsewhere.
struct RaiunSettingsRowSurface: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunChromeSurface.menu.storageKey)
  private var menuAppearance = RaiunSurfaceFinish.opaque.rawValue
  let kind: RaiunSettingsSurfaceKind

  private var isCompact: Bool {
    UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass != .regular
  }

  private var usesTranslucentSurfaces: Bool {
    RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
      isCompact: isCompact, reduceTransparency: reduceTransparency,
      menuAppearance: menuAppearance)
  }

  func body(content: Content) -> some View {
    if usesTranslucentSurfaces {
      content.listRowBackground(theme.surface.opacity(kind.opacity))
    } else {
      content
    }
  }
}

extension View {
  func raiunSettingsRowSurface(_ kind: RaiunSettingsSurfaceKind = .card) -> some View {
    modifier(RaiunSettingsRowSurface(kind: kind))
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
