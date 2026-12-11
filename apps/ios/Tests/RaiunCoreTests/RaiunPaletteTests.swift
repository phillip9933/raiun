import Foundation
import RaiunCore
import XCTest

final class RaiunPaletteTests: XCTestCase {
  func testStormRetainsExistingIOSRolesAndIgnoresStoredCustomSeeds() {
    let seeds = RaiunPaletteSeeds(primary: 0xFFFFFF, secondary: 0, tertiary: 0xFF00FF)!
    let selection = RaiunPaletteSelection(seeds: seeds)
    XCTAssertEqual(selection.seeds, seeds)
    for dark in [false, true] {
      let roles = selection.resolved(dark: dark)
      XCTAssertEqual(roles.primary, dark ? 0x77D8D1 : 0x006A68)
      XCTAssertEqual(roles.canvas, dark ? 0x11181C : 0xF6F8FA)
      XCTAssertEqual(roles.surface, dark ? 0x192327 : 0xFFFFFF)
      XCTAssertEqual(roles.selectedTile, dark ? 0x324B50 : 0xCFE6F1)
      XCTAssertEqual(roles.onSelectedTile, dark ? 0xCDE7EC : 0x071E26)
      XCTAssertEqual(roles.settingsCard, dark ? 0x293A40 : 0xE9EEF0)
      XCTAssertEqual(roles.mutedText, dark ? 0xADBEC6 : 0x52636D)
      XCTAssertEqual(roles.divider, dark ? 0x34464E : 0xDCE3E7)
    }
  }

  func testSeedAndHexInputBoundaries() {
    XCTAssertNil(RaiunPaletteSeeds(primary: -1, secondary: 0, tertiary: 0))
    XCTAssertNil(RaiunPaletteSeeds(primary: 0, secondary: 0x1000000, tertiary: 0))
    XCTAssertNil(RaiunPaletteSeeds(primary: 0, secondary: 0, tertiary: Int.max))
    XCTAssertEqual(RaiunPaletteSelection.parseHex("#00aBcF"), 0x00ABCF)
    XCTAssertEqual(RaiunPaletteSelection.parseHex("FFFFFF"), 0xFFFFFF)
    XCTAssertEqual(RaiunPaletteSelection.hex(0x006A68), "#006A68")
    let invalid = [
      "FFF", "FFFFFFFF", "##123456", " 123456", "123456\n", "0x123456", "１２３４５６", "G12345",
    ]
    for input in invalid {
      XCTAssertNil(RaiunPaletteSelection.parseHex(input), input)
    }
  }

  func testAllAccentsRemainReadableOnAppSurfacesIncludingExtremeCustomSeeds() {
    let samples = [0, 0xFFFFFF, 0x808080, 0xFF0000, 0x00FF00, 0x0000FF, 0xFFFF00]
    for palette in RaiunPalette.allCases {
      for sample in samples {
        let seeds = RaiunPaletteSeeds(primary: sample, secondary: sample, tertiary: sample)!
        for dark in [false, true] {
          let roles = RaiunPaletteSelection(palette: palette, seeds: seeds).resolved(dark: dark)
          for foreground in [roles.primary, roles.secondary, roles.tertiary, roles.mutedText] {
            for background in [roles.canvas, roles.surface, roles.settingsCard] {
              XCTAssertGreaterThanOrEqual(
                contrast(foreground, background), 4.5, "\(palette) \(dark) \(sample)")
            }
          }
          XCTAssertGreaterThanOrEqual(
            contrast(roles.onSelectedTile, roles.selectedTile), 4.5,
            "\(palette) \(dark) \(sample) selected tile")
        }
      }
    }
  }

  func testPresetsMatchAndroidSeedsRatherThanStoredCustomColors() {
    let presets: [(RaiunPalette, Int, Int, Int)] = [
      (.ocean, 0x2764C4, 0x3751A4, 0x08768B),
      (.forest, 0x387747, 0x60772F, 0x845D2E),
      (.sunset, 0xC24F33, 0x9B365D, 0x956400),
      (.orchid, 0x7549AA, 0xA83881, 0x4469BC),
    ]
    for (palette, primary, secondary, tertiary) in presets {
      let seeds = RaiunPaletteSeeds(primary: primary, secondary: secondary, tertiary: tertiary)!
      for dark in [false, true] {
        XCTAssertEqual(
          RaiunPaletteSelection(palette: palette).resolved(dark: dark),
          RaiunPaletteSelection(palette: .custom, seeds: seeds).resolved(dark: dark))
      }
    }
  }

  func testPhotoTintMaintainsContrastAgainstTheWorstPhotoPixel() {
    let custom = RaiunPaletteSeeds(primary: 0x808080, secondary: 0xEE99AA, tertiary: 0x007777)!
    for choice in RaiunPalette.allCases {
      let palette = RaiunPaletteSelection(palette: choice, seeds: custom)
      for dark in [false, true] {
        let roles = palette.resolved(dark: dark)
        let pixel = dark ? 255.0 : 0.0
        for usesSurface in [false, true] {
          let base = usesSurface ? roles.surface : roles.canvas
          let minimum = usesSurface ? 0.67 : 0.69
          let opacity = palette.photoTintOpacity(
            dark: dark, usesSurface: usesSurface, minimum: minimum)
          XCTAssertGreaterThanOrEqual(opacity, minimum)
          XCTAssertLessThanOrEqual(opacity, 1)
          let backdrop = [16, 8, 0].reduce(0) { result, shift in
            let channel = Double((base >> shift) & 255)
            return result | (Int((channel * opacity + pixel * (1 - opacity)).rounded()) << shift)
          }
          XCTAssertGreaterThanOrEqual(contrast(roles.primary, backdrop), 4.5)
          XCTAssertGreaterThanOrEqual(contrast(roles.mutedText, backdrop), 4.5)
        }
      }
    }
  }

  private func contrast(_ first: Int, _ second: Int) -> Double {
    func luminance(_ rgb: Int) -> Double {
      let channels = [Double((rgb >> 16) & 255), Double((rgb >> 8) & 255), Double(rgb & 255)]
      let linear = channels.map { channel -> Double in
        let c = channel / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
      }
      return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
    }
    let a = luminance(first)
    let b = luminance(second)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }
}
