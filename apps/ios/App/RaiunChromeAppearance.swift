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
    case .topBar: "Top bar"
    case .dock: "Bottom navigation"
    case .menu: "Menus"
    }
  }

  var sliderTitle: LocalizedStringKey {
    switch self {
    case .topBar: "Top bar blur"
    case .dock: "Dock blur"
    case .menu: "Menu blur"
    }
  }

  var accessibilityID: String { "settings.\(rawValue)-appearance" }
}

/// Opaque is distinct from enabled glass at zero. Keep the four original
/// preference strings readable so an upgrade never changes a saved selection.
struct RaiunSurfaceFinish: RawRepresentable, Equatable, Sendable {
  let percent: Int?
  static let opaque = Self(percent: nil)
  static let clear = Self(percent: 0)
  static let glass = Self(percent: 50)
  static let blurred = Self(percent: 100)

  private init(percent: Int?) { self.percent = percent }

  static func glass(percent: Int) -> Self {
    Self(percent: min(100, max(0, percent)))
  }

  init?(rawValue: String) {
    switch rawValue {
    case "opaque": self = .opaque
    case "clear": self = .clear
    case "glass": self = .glass
    case "blurred": self = .blurred
    default:
      guard rawValue.hasPrefix("glass-"), let value = Int(rawValue.dropFirst(6)),
        (0...100).contains(value), rawValue == "glass-\(value)"
      else { return nil }
      self = .glass(percent: value)
    }
  }

  var rawValue: String {
    switch percent {
    case nil: "opaque"
    case 0: "clear"
    case 50: "glass"
    case 100: "blurred"
    case let value?: "glass-\(value)"
    }
  }

  var fraction: Double { Double(percent ?? 0) / 100 }
  // All glass surfaces share the canvas crop and its contrast floor. Only blur changes.
  static let wallpaperFloor = 0.69
  var drawsDockOutline: Bool { percent == nil }
  var blurRadius: CGFloat { CGFloat(20 * fraction) }
}

struct RaiunChromeBackground: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.raiunWallpaper) private var photo
  let finish: RaiunSurfaceFinish

  var body: some View {
    surface
      .accessibilityHidden(true)
      .allowsHitTesting(false)
  }

  @ViewBuilder private var surface: some View {
    if reduceTransparency || finish == .opaque {
      theme.surface
    } else if photo != nil {
      RaiunWallpaperCanvas(blur: finish.blurRadius)
    } else {
      // No admitted wallpaper is available. Keep the underlying content private.
      theme.surface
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
  var body: some View {
    Form {
      ForEach([RaiunChromeSurface.dock, .topBar, .menu], id: \.self) { surface in
        Section {
          GlassControl(surface: surface)
            .raiunSettingsRowSurface()
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Glass")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityIdentifier("settings.glass.controls")
    .opaqueNavigationBarOnModernIOS()
  }
}

private struct GlassControl: View {
  @Environment(\.raiunTheme) private var theme
  @AppStorage private var stored: String
  @State private var draft: Double?
  @State private var dragging = false
  let surface: RaiunChromeSurface

  init(surface: RaiunChromeSurface) {
    self.surface = surface
    _stored = AppStorage(wrappedValue: RaiunSurfaceFinish.opaque.rawValue, surface.storageKey)
  }

  private var finish: RaiunSurfaceFinish { RaiunSurfaceFinish(rawValue: stored) ?? .opaque }

  private var enabled: Binding<Bool> {
    Binding(
      get: { finish.percent != nil },
      set: { on in
        dragging = false
        draft = nil
        stored = (on ? RaiunSurfaceFinish.glass : .opaque).rawValue
      })
  }

  var body: some View {
    Toggle(isOn: enabled) {
      HStack(spacing: 8) {
        Text(surface.title).fixedSize(horizontal: false, vertical: true)
        if let percent = finish.percent {
          Text((draft ?? Double(percent)) / 100, format: .percent.precision(.fractionLength(0)))
            .monospacedDigit()
            .foregroundStyle(theme.mutedText)
            .layoutPriority(1)
            .accessibilityHidden(true)
        }
      }
    }
    .frame(minHeight: 44)
    .accessibilityIdentifier(surface.accessibilityID)
    if let percent = finish.percent {
      VStack(alignment: .leading, spacing: 0) {
        Text("Blur").font(.subheadline).foregroundStyle(theme.mutedText)
        Slider(
          value: Binding(
            get: { draft ?? Double(percent) },
            set: { value in
              if dragging { draft = value } else { save(Int(value.rounded())) }
            }),
          in: 0...100, step: 1,
          onEditingChanged: { editing in
            dragging = editing
            if !editing, let draft { save(Int(draft.rounded())) }
          }
        )
        .accessibilityLabel(Text(surface.sliderTitle))
        .accessibilityIdentifier(surface.accessibilityID + ".opacity")
        .accessibilityAdjustableAction { direction in
          switch direction {
          case .increment: save(percent + 1)
          case .decrement: save(percent - 1)
          @unknown default: break
          }
        }
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 4) {
            stop(Text("Clear"), percent: 0, current: percent)
            Spacer(minLength: 0)
            presets(percent)
            Spacer(minLength: 0)
            stop(Text("Blurred"), percent: 100, current: percent)
          }
          VStack(spacing: 0) {
            HStack {
              stop(Text("Clear"), percent: 0, current: percent)
              Spacer()
              stop(Text("Blurred"), percent: 100, current: percent)
            }
            ViewThatFits(in: .horizontal) {
              HStack { presets(percent) }
              VStack { presets(percent) }
            }
          }
        }
        .font(.caption)
        .foregroundStyle(theme.mutedText)
      }
    }
  }

  private func stop(_ label: some View, percent: Int, current: Int) -> some View {
    Button {
      save(percent)
    } label: {
      label
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(current == percent ? theme.onSelectedTile : theme.accent)
        .padding(.horizontal, 4)
        .frame(minWidth: 44, minHeight: 44)
        .background(current == percent ? theme.selectedTile : .clear, in: Capsule())
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(current == percent ? .isSelected : [])
    .accessibilityIdentifier(surface.accessibilityID + ".preset.\(percent)")
  }

  private func presets(_ current: Int) -> some View {
    ForEach([25, 50, 75], id: \.self) { value in
      stop(
        Text(Double(value) / 100, format: .percent.precision(.fractionLength(0)))
          .monospacedDigit().fixedSize(),
        percent: value, current: current)
    }
  }

  private func save(_ percent: Int) {
    draft = nil
    guard finish.percent != nil else { return }
    stored = RaiunSurfaceFinish.glass(percent: percent).rawValue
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
    guard !reduceTransparency, let percent = finish.percent else {
      return AnyShapeStyle(theme.surface)
    }
    // Native navigation bars support material steps rather than a blur radius.
    switch percent {
    case 0: return AnyShapeStyle(theme.surface.opacity(0.84))
    case 1...33: return AnyShapeStyle(.ultraThinMaterial)
    case 34...66: return AnyShapeStyle(.thinMaterial)
    default: return AnyShapeStyle(.regularMaterial)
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
  var blur: CGFloat = 0
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunWallpaper) private var photo
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    Group {
      if let photo {
        let opacity = theme.photoTintOpacity(
          dark: colorScheme == .dark, usesSurface: false, minimum: RaiunSurfaceFinish.wallpaperFloor
        )
        RaiunWallpaperLayer(photo: photo, blur: blur).overlay(theme.canvas.opacity(opacity))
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
