import XCTest

@testable import Raiun

final class RaiunGlassTests: XCTestCase {
  func testLegacyValuesKeepTheirMeaningAndOpaqueIsNotClear() {
    XCTAssertEqual(RaiunSurfaceFinish(rawValue: "opaque"), .opaque)
    XCTAssertNil(RaiunSurfaceFinish.opaque.percent)
    XCTAssertNotEqual(RaiunSurfaceFinish.opaque, .clear)
    for (value, percent) in [("clear", 0), ("glass", 50), ("blurred", 100)] {
      XCTAssertEqual(RaiunSurfaceFinish(rawValue: value)?.percent, percent)
      XCTAssertEqual(RaiunSurfaceFinish.glass(percent: percent).rawValue, value)
    }
    XCTAssertEqual(RaiunSurfaceFinish.glass(percent: -1), .clear)
    XCTAssertEqual(RaiunSurfaceFinish.glass(percent: 101), .blurred)
  }

  func testEveryGlassStepPersistsAndRetainsTheLegibilityFloor() {
    XCTAssertTrue(RaiunSurfaceFinish.opaque.drawsDockOutline)
    XCTAssertEqual(RaiunSurfaceFinish.wallpaperFloor, 0.69)
    for percent in 0...100 {
      let finish = RaiunSurfaceFinish.glass(percent: percent)
      XCTAssertEqual(RaiunSurfaceFinish(rawValue: finish.rawValue), finish)
      XCTAssertEqual(finish.percent, percent)
      XCTAssertEqual(finish.blurRadius, CGFloat(percent) / 5, accuracy: 0.0001)
      XCTAssertFalse(finish.drawsDockOutline)
      XCTAssertTrue(
        RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
          isCompact: true, reduceTransparency: false, menuAppearance: finish.rawValue))
      XCTAssertFalse(
        RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
          isCompact: true, reduceTransparency: true, menuAppearance: finish.rawValue))
      XCTAssertFalse(
        RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
          isCompact: false, reduceTransparency: false, menuAppearance: finish.rawValue))
    }
  }

  func testMalformedValuesUseSolidSurfacesAndKeysRemainIndependent() {
    for raw in ["", "50", "glass-", "glass-101", "glass--1", "glass-01", "glass-1.5", "clear "] {
      XCTAssertNil(RaiunSurfaceFinish(rawValue: raw))
      XCTAssertFalse(
        RaiunSettingsSurfacePolicy.usesTranslucentSurfaces(
          isCompact: true, reduceTransparency: false, menuAppearance: raw))
    }
    XCTAssertEqual(RaiunChromeSurface.dock.storageKey, "compactDockAppearance")
    XCTAssertEqual(RaiunChromeSurface.topBar.storageKey, "topBarAppearance")
    XCTAssertEqual(RaiunChromeSurface.menu.storageKey, "menuAppearance")
  }
}
