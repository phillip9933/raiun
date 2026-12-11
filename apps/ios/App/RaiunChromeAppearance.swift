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
              Image(systemName: "checkmark")
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
            }
          }
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("\(surface.accessibilityID).\(finish.rawValue)")
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .raiunSettingsRowSurface()
      }
    }
    .environment(\.defaultMinListRowHeight, 52)
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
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

/// Keep unselected tiles legible over the same canvas used by Files.
struct RaiunFileTileSurface: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunWallpaper) private var photo
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    let opacity =
      photo != nil && !reduceTransparency
      ? theme.photoTintOpacity(dark: colorScheme == .dark, minimum: 0.42) : 1
    theme.surface.opacity(opacity)
  }
}

private struct RaiunWallpaperLayer: View {
  @Environment(\.raiunWallpaperViewport) private var viewport
  let photo: UIImage
  var blur: CGFloat = 0

  var body: some View {
    GeometryReader { region in
      let hasViewport = viewport.width > 0 && viewport.height > 0
      let cropSize = hasViewport ? viewport : region.size
      let origin =
        hasViewport
        ? region.frame(in: .named(RaiunWallpaperGeometry.spaceName)).origin : .zero
      let image = Image(uiImage: photo)
      let imageSize = photo.size
      let blurRadius = blur
      // Draw the shared crop into this surface instead of laying out an oversized
      // Image. A screen-sized descendant can expand the dock's accessibility frame.
      Canvas { graphics, surfaceSize in
        guard imageSize.width > 0, imageSize.height > 0,
          cropSize.width > 0, cropSize.height > 0
        else { return }
        let scale = max(cropSize.width / imageSize.width, cropSize.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        let crop = CGRect(
          x: (cropSize.width - width) / 2 - origin.x,
          y: (cropSize.height - height) / 2 - origin.y,
          width: width, height: height)
        var context = graphics
        context.clip(to: Path(CGRect(origin: .zero, size: surfaceSize)))
        if blurRadius > 0 { context.addFilter(.blur(radius: blurRadius, options: .opaque)) }
        let resolved = context.resolve(image)
        context.draw(resolved, in: crop)
      }
    }
    .environment(\.layoutDirection, .leftToRight)
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }
}
