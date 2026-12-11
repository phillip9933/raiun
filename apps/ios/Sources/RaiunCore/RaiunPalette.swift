import Foundation

public enum RaiunPalette: String, CaseIterable, Sendable {
  case storm, ocean, forest, sunset, orchid, custom
}

/// Opaque 24-bit sRGB inputs, independent of the selected preset.
public struct RaiunPaletteSeeds: Equatable, Sendable {
  public let primary: Int
  public let secondary: Int
  public let tertiary: Int

  public init?(primary: Int, secondary: Int, tertiary: Int) {
    guard [primary, secondary, tertiary].allSatisfy({ (0...0xFFFFFF).contains($0) }) else {
      return nil
    }
    self.primary = primary
    self.secondary = secondary
    self.tertiary = tertiary
  }

  public static let storm = RaiunPaletteSeeds(
    primary: 0x006A68, secondary: 0x20434F, tertiary: 0x005C73)!
}

public struct RaiunPaletteRoles: Equatable, Sendable {
  public let primary: Int
  public let secondary: Int
  public let tertiary: Int
  public let canvas: Int
  public let surface: Int
  public let selectedTile: Int
  public let onSelectedTile: Int
  public let settingsCard: Int
  public let mutedText: Int
  public let divider: Int
}

public struct RaiunPaletteSelection: Equatable, Sendable {
  public let palette: RaiunPalette
  public let seeds: RaiunPaletteSeeds

  public init(palette: RaiunPalette = .storm, seeds: RaiunPaletteSeeds = .storm) {
    self.palette = palette
    self.seeds = seeds
  }

  /// Accept six ASCII hex digits, optionally prefixed with one #.
  public static func parseHex(_ value: String) -> Int? {
    let digits = value.hasPrefix("#") ? String(value.dropFirst()) : value
    guard digits.utf8.count == 6,
      digits.utf8.allSatisfy({ byte in
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
      })
    else { return nil }
    return Int(digits, radix: 16)
  }

  public static func hex(_ rgb: Int) -> String {
    precondition((0...0xFFFFFF).contains(rgb), "Expected a 24-bit sRGB value")
    return String(format: "#%06X", rgb)
  }

  public func resolved(dark: Bool) -> RaiunPaletteRoles {
    let colors = resolvedSeeds
    let direction = dark ? 0xFFFFFF : 0x000000
    let baseCanvas = dark ? 0x11181C : 0xF6F8FA
    let baseSurface = dark ? 0x192327 : 0xFFFFFF
    let canvas = palette == .storm ? baseCanvas : Self.mix(baseCanvas, colors.primary, 0.05)
    let surface = palette == .storm ? baseSurface : Self.mix(baseSurface, colors.primary, 0.035)
    let baseSettingsCard = dark ? 0x293A40 : 0xE9EEF0
    let settingsCard =
      palette == .storm ? baseSettingsCard : Self.mix(baseSettingsCard, colors.primary, 0.035)
    let backgrounds = [canvas, surface, settingsCard]
    let primary =
      palette == .storm
      ? (dark ? 0x77D8D1 : 0x006A68)
      : Self.accessible(colors.primary, toward: direction, backgrounds: backgrounds)
    let secondary = Self.accessible(colors.secondary, toward: direction, backgrounds: backgrounds)
    let tertiary = Self.accessible(colors.tertiary, toward: direction, backgrounds: backgrounds)
    let selectedTile =
      palette == .storm
      ? (dark ? 0x324B50 : 0xCFE6F1)
      : Self.mix(colors.secondary, dark ? 0x000000 : 0xFFFFFF, dark ? 0.63 : 0.78)
    let onSelectedTile =
      palette == .storm
      ? (dark ? 0xCDE7EC : 0x071E26)
      : Self.accessible(
        Self.mix(colors.secondary, direction, 0.82), toward: direction, backgrounds: [selectedTile])
    let muted = dark ? 0xADBEC6 : 0x52636D
    return RaiunPaletteRoles(
      primary: primary, secondary: secondary, tertiary: tertiary,
      canvas: canvas, surface: surface, selectedTile: selectedTile, onSelectedTile: onSelectedTile,
      settingsCard: settingsCard,
      mutedText: palette == .storm
        ? muted : Self.accessible(muted, toward: direction, backgrounds: backgrounds),
      divider: dark ? 0x34464E : 0xDCE3E7)
  }

  /// Returns a tint that keeps controls readable even over the lightest or darkest photo pixel.
  public func photoTintOpacity(dark: Bool, usesSurface: Bool, minimum: Double) -> Double {
    let roles = resolved(dark: dark)
    let base = usesSurface ? roles.surface : roles.canvas
    let worstPixel = dark ? 0xFFFFFF : 0x000000
    let minimum = min(1, max(0, minimum))
    for step in 0...16 {
      let opacity = minimum + (1 - minimum) * Double(step) / 16
      let background = Self.mix(worstPixel, base, opacity)
      if [roles.primary, roles.mutedText].allSatisfy({ Self.contrast($0, background) >= 4.5 }) {
        return opacity
      }
    }
    return 1
  }

  private var resolvedSeeds: RaiunPaletteSeeds {
    switch palette {
    case .storm: .storm
    case .ocean: RaiunPaletteSeeds(primary: 0x2764C4, secondary: 0x3751A4, tertiary: 0x08768B)!
    case .forest: RaiunPaletteSeeds(primary: 0x387747, secondary: 0x60772F, tertiary: 0x845D2E)!
    case .sunset: RaiunPaletteSeeds(primary: 0xC24F33, secondary: 0x9B365D, tertiary: 0x956400)!
    case .orchid: RaiunPaletteSeeds(primary: 0x7549AA, secondary: 0xA83881, tertiary: 0x4469BC)!
    case .custom: seeds
    }
  }

  private static func mix(_ first: Int, _ second: Int, _ fraction: Double) -> Int {
    [16, 8, 0].reduce(0) { result, shift in
      let a = Double((first >> shift) & 255)
      let b = Double((second >> shift) & 255)
      return result | (Int((a + (b - a) * fraction).rounded()) << shift)
    }
  }

  private static func accessible(_ color: Int, toward direction: Int, backgrounds: [Int]) -> Int {
    // Check quantized output against every surface, with rounding headroom above WCAG AA.
    for step in 0...32 {
      let candidate = mix(color, direction, Double(step) / 32)
      if backgrounds.allSatisfy({ contrast(candidate, $0) >= 4.6 }) { return candidate }
    }
    return direction
  }

  private static func luminance(_ color: Int) -> Double {
    zip([16, 8, 0], [0.2126, 0.7152, 0.0722]).reduce(0) { result, channel in
      let value = Double((color >> channel.0) & 255) / 255
      let linear = value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
      return result + linear * channel.1
    }
  }

  private static func contrast(_ first: Int, _ second: Int) -> Double {
    let a = luminance(first)
    let b = luminance(second)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }
}
