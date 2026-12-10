import SwiftUI
import UIKit

enum RaiunChromeSurface: String {
  case topBar = "top-bar"
  case dock, menu

  var storageKey: String {
    switch self {
    case .topBar: "topBarAppearance"
    case .dock: "compactDockAppearance"
    case .menu: "menuAppearance"
    }
  }

  var title: LocalizedStringKey {
    switch self {
    case .topBar: "Top bar appearance"
    case .dock: "Dock appearance"
    case .menu: "Menu appearance"
    }
  }

  var accessibilityID: String { "settings.\(rawValue)-appearance" }
}

enum RaiunSurfaceFinish: String, CaseIterable {
  case opaque, clear, blurred, glass

  var title: LocalizedStringKey {
    switch self {
    case .opaque: "Opaque"
    case .clear: "Clear"
    case .glass: "Glass"
    case .blurred: "Blurred"
    }
  }
}

struct RaiunChromeBackground: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.raiunWallpaper) private var photo
  @Environment(\.colorScheme) private var colorScheme
  let finish: RaiunSurfaceFinish

  var body: some View {
    surface
      .accessibilityHidden(true)
      .allowsHitTesting(false)
  }

  @ViewBuilder private var surface: some View {
    switch reduceTransparency ? .opaque : finish {
    case .opaque:
      theme.surface
    case .clear:
      if let photo {
        RaiunWallpaperLayer(photo: photo).overlay(photoTint(minimum: 0.67))
      } else {
        theme.surface.opacity(0.84)
      }
    case .glass:
      photoOrMaterial(.ultraThin, blur: 6)
        .overlay(photo == nil ? theme.surface.opacity(0.88) : photoTint(minimum: 0.72))
        .overlay(Rectangle().strokeBorder(theme.divider.opacity(0.65)))
    case .blurred:
      photoOrMaterial(.regular, blur: 18)
        .overlay(photo == nil ? theme.surface.opacity(0.90) : photoTint(minimum: 0.76))
    }
  }

  private func photoTint(minimum: Double) -> Color {
    theme.surface.opacity(theme.photoTintOpacity(dark: colorScheme == .dark, minimum: minimum))
  }

  @ViewBuilder private func photoOrMaterial(_ material: Material, blur: CGFloat) -> some View {
    if let photo {
      RaiunWallpaperLayer(photo: photo, blur: blur)
    } else {
      Rectangle().fill(material)
    }
  }
}

struct RaiunMenuBackground: View {
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunChromeSurface.menu.storageKey)
  private var preference = RaiunSurfaceFinish.opaque.rawValue

  var body: some View {
    Group {
      let finish = RaiunSurfaceFinish(rawValue: preference) ?? .opaque
      if finish == .opaque {
        theme.canvas
      } else {
        RaiunChromeBackground(finish: finish)
      }
    }
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }
}

struct RaiunChromeAppearanceSettings: View {
  @Environment(\.raiunTheme) private var theme
  @AppStorage private var stored: String
  let surface: RaiunChromeSurface

  init(surface: RaiunChromeSurface) {
    self.surface = surface
    _stored = AppStorage(wrappedValue: RaiunSurfaceFinish.opaque.rawValue, surface.storageKey)
  }

  var body: some View {
    List {
      ForEach(RaiunSurfaceFinish.allCases, id: \.self) { finish in
        let selected = finish == (RaiunSurfaceFinish(rawValue: stored) ?? .opaque)
        Button {
          stored = finish.rawValue
        } label: {
          HStack {
            Text(finish.title).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if selected {
              Image(systemName: "checkmark").accessibilityHidden(true)
            }
          }
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("\(surface.accessibilityID).\(finish.rawValue)")
      }
    }
    .scrollContentBackground(.hidden)
    .background(theme.canvas)
    .navigationTitle(surface.title)
    .navigationBarTitleDisplayMode(.inline)
    .opaqueNavigationBarOnModernIOS()
  }
}

struct RaiunDestinationBarAppearance: ViewModifier {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @AppStorage(RaiunChromeSurface.topBar.storageKey)
  private var stored = RaiunSurfaceFinish.opaque.rawValue
  let enabled: Bool

  func body(content: Content) -> some View {
    if enabled {
      content.toolbarBackground(barStyle, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    } else {
      content
    }
  }

  private var barStyle: AnyShapeStyle {
    let finish = RaiunSurfaceFinish(rawValue: stored) ?? .opaque
    switch reduceTransparency ? .opaque : finish {
    case .opaque: return AnyShapeStyle(theme.surface)
    case .clear: return AnyShapeStyle(theme.surface.opacity(0.84))
    case .glass: return AnyShapeStyle(.ultraThinMaterial)
    case .blurred: return AnyShapeStyle(.regularMaterial)
    }
  }
}

private struct RaiunWallpaperKey: EnvironmentKey {
  static var defaultValue: UIImage? { nil }
}

private struct RaiunWallpaperViewportKey: EnvironmentKey {
  static let defaultValue = CGSize.zero
}

extension EnvironmentValues {
  var raiunWallpaper: UIImage? {
    get { self[RaiunWallpaperKey.self] }
    set { self[RaiunWallpaperKey.self] = newValue }
  }

  fileprivate var raiunWallpaperViewport: CGSize {
    get { self[RaiunWallpaperViewportKey.self] }
    set { self[RaiunWallpaperViewportKey.self] = newValue }
  }
}

/// The browser, drawer and dock show aligned portions of the same screen-sized crop.
struct RaiunWallpaperGeometry: ViewModifier {
  static let spaceName = "raiun-wallpaper-viewport"

  func body(content: Content) -> some View {
    GeometryReader { viewport in
      content.environment(\.raiunWallpaperViewport, viewport.size)
    }
    .coordinateSpace(name: Self.spaceName)
  }
}

struct RaiunWallpaperCanvas: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunWallpaper) private var photo
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    Group {
      if let photo {
        let opacity = theme.photoTintOpacity(
          dark: colorScheme == .dark, usesSurface: false, minimum: 0.69)
        RaiunWallpaperLayer(photo: photo).overlay(theme.canvas.opacity(opacity))
      } else {
        theme.canvas
      }
    }
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }
}

private struct RaiunWallpaperLayer: View {
  @Environment(\.raiunWallpaperViewport) private var viewport
  let photo: UIImage
  var blur: CGFloat = 0

  var body: some View {
    GeometryReader { region in
      let hasViewport = viewport.width > 0 && viewport.height > 0
      let size = hasViewport ? viewport : region.size
      let origin =
        hasViewport
        ? region.frame(in: .named(RaiunWallpaperGeometry.spaceName)).origin : .zero
      Image(uiImage: photo).resizable().scaledToFill()
        .frame(width: size.width, height: size.height)
        .clipped()
        .blur(radius: blur, opaque: true)
        .offset(x: -origin.x, y: -origin.y)
        .frame(width: region.size.width, height: region.size.height, alignment: .topLeading)
        .clipped()
    }
    .environment(\.layoutDirection, .leftToRight)
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }
}
