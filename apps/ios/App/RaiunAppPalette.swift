import RaiunCore
import SwiftUI
import UIKit

enum RaiunPalettePreference {
  static let key = "themePaletteSelection"

  static func selection(from value: String) -> RaiunPaletteSelection {
    let fields = value.split(separator: ",", omittingEmptySubsequences: false)
    guard fields.count == 4, let palette = RaiunPalette(rawValue: String(fields[0])),
      let primary = RaiunPaletteSelection.parseHex(String(fields[1])),
      let secondary = RaiunPaletteSelection.parseHex(String(fields[2])),
      let tertiary = RaiunPaletteSelection.parseHex(String(fields[3])),
      let seeds = RaiunPaletteSeeds(primary: primary, secondary: secondary, tertiary: tertiary)
    else { return RaiunPaletteSelection() }
    return RaiunPaletteSelection(palette: palette, seeds: seeds)
  }

  static func encode(_ selection: RaiunPaletteSelection) -> String {
    [
      selection.palette.rawValue,
      RaiunPaletteSelection.hex(selection.seeds.primary),
      RaiunPaletteSelection.hex(selection.seeds.secondary),
      RaiunPaletteSelection.hex(selection.seeds.tertiary),
    ].joined(separator: ",")
  }
}

struct RaiunAppPalette: Sendable {
  static let storm = Self(RaiunPaletteSelection())

  private let selection: RaiunPaletteSelection
  private let light: RaiunPaletteRoles
  private let dark: RaiunPaletteRoles

  init(_ selection: RaiunPaletteSelection) {
    self.selection = selection
    light = selection.resolved(dark: false)
    dark = selection.resolved(dark: true)
  }

  var accent: Color { adaptive(\.primary) }
  var folder: Color { accent }
  var fileIcon: Color { selection.palette == .storm ? accent : adaptive(\.secondary) }
  var transferAccent: Color { selection.palette == .storm ? accent : adaptive(\.tertiary) }
  var canvas: Color { adaptive(\.canvas) }
  var surface: Color { adaptive(\.surface) }
  var selectedTile: Color { adaptive(\.selectedTile) }
  var onSelectedTile: Color { adaptive(\.onSelectedTile) }
  var settingsCard: Color { adaptive(\.settingsCard) }
  var mutedText: Color { adaptive(\.mutedText) }
  var divider: Color { adaptive(\.divider) }

  func photoTintOpacity(dark: Bool, usesSurface: Bool = true, minimum: Double) -> Double {
    selection.photoTintOpacity(dark: dark, usesSurface: usesSurface, minimum: minimum)
  }

  static func color(_ rgb: Int) -> Color { Color(uiColor: uiColor(rgb)) }

  private func adaptive(_ key: KeyPath<RaiunPaletteRoles, Int>) -> Color {
    let lightRGB = light[keyPath: key]
    let darkRGB = dark[keyPath: key]
    return Color(
      uiColor: UIColor { traits in
        Self.uiColor(traits.userInterfaceStyle == .dark ? darkRGB : lightRGB)
      })
  }

  private static func uiColor(_ rgb: Int) -> UIColor {
    UIColor(
      red: CGFloat((rgb >> 16) & 0xFF) / 255,
      green: CGFloat((rgb >> 8) & 0xFF) / 255,
      blue: CGFloat(rgb & 0xFF) / 255,
      alpha: 1)
  }
}

private struct RaiunPaletteKey: EnvironmentKey {
  static let defaultValue = RaiunAppPalette.storm
}

extension EnvironmentValues {
  var raiunTheme: RaiunAppPalette {
    get { self[RaiunPaletteKey.self] }
    set { self[RaiunPaletteKey.self] = newValue }
  }
}

struct RaiunPaletteScope: ViewModifier {
  @AppStorage(RaiunPalettePreference.key) private var preference = ""

  func body(content: Content) -> some View {
    let theme = RaiunAppPalette(RaiunPalettePreference.selection(from: preference))
    content.tint(theme.accent).environment(\.raiunTheme, theme)
  }
}
