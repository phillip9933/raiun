import SwiftUI
import UIKit

enum RaiunChromeSurface: String {
  case topBar = "top-bar", dock, menu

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
  case opaque, clear, glass, blurred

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
  let finish: RaiunSurfaceFinish

  var body: some View {
    switch reduceTransparency ? .opaque : finish {
    case .opaque:
      theme.surface
    case .clear:
      theme.surface.opacity(0.84)
    case .glass:
      Rectangle().fill(.ultraThinMaterial)
        .overlay(theme.surface.opacity(0.88))
        .overlay(Rectangle().strokeBorder(theme.divider.opacity(0.65)))
    case .blurred:
      Rectangle().fill(.regularMaterial).overlay(theme.surface.opacity(0.90))
    }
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

extension EnvironmentValues {
  var raiunWallpaper: UIImage? {
    get { self[RaiunWallpaperKey.self] }
    set { self[RaiunWallpaperKey.self] = newValue }
  }
}

struct RaiunWallpaperCanvas: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunWallpaper) private var photo

  var body: some View {
    if let photo {
      GeometryReader { geometry in
        Image(uiImage: photo).resizable().scaledToFill()
          .frame(width: geometry.size.width, height: geometry.size.height)
          .clipped()
      }
      .overlay(theme.canvas.opacity(0.84))
      .accessibilityHidden(true)
      .allowsHitTesting(false)
    } else {
      theme.canvas
    }
  }
}
