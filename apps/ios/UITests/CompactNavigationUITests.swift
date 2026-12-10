import XCTest

final class CompactNavigationUITests: XCTestCase {
  @MainActor
  func testPinsAndDockAppearanceSaveAndKeepOtherDestinationsInMenu() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark"]
    app.launch()
    defer { app.terminate() }

    let dock = app.descendants(matching: .any)["navigation.dock"]
    XCTAssertTrue(dock.waitForExistence(timeout: 10))
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "spaces"])
    capture(app, name: "storm-five-dock-items")

    try SettingsNavigation.open(in: app)
    app.buttons["settings.appearance-link"].tap()
    app.buttons["settings.tab-order"].tap()
    let unpin = app.buttons["settings.tab-order.spaces.pin"]
    let pinOffline = app.buttons["settings.tab-order.offline.pin"]
    XCTAssertTrue(unpin.waitForExistence(timeout: 5))
    XCTAssertFalse(pinOffline.isEnabled)
    unpin.tap()
    XCTAssertTrue(pinOffline.isEnabled)
    pinOffline.tap()
    capture(app, name: "bottom-navigation-pins-and-order")
    app.buttons["settings.tab-order.cancel"].tap()
    app.buttons["settings.tab-order"].tap()
    XCTAssertTrue(unpin.waitForExistence(timeout: 5))
    XCTAssertFalse(pinOffline.isEnabled)
    unpin.tap()
    pinOffline.tap()
    app.buttons["settings.tab-order.save"].tap()

    app.buttons["settings.dock-appearance"].tap()
    let blur = app.buttons["settings.dock-appearance.blurred"]
    XCTAssertTrue(blur.waitForExistence(timeout: 5))
    blur.tap()
    XCTAssertTrue(blur.isSelected)
    app.navigationBars["Dock appearance"].buttons["Appearance"].tap()
    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()

    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "offline"])
    capture(app, name: "storm-blurred-custom-dock")
    let menu = app.buttons["navigation.menu"]
    XCTAssertTrue(menu.isHittable)
    menu.tap()
    XCTAssertTrue(app.buttons["navigation.menu.spaces"].isHittable)
    XCTAssertTrue(app.buttons["navigation.menu.transfers"].isHittable)
    XCTAssertTrue(app.buttons["navigation.settings"].isHittable)
    XCTAssertFalse(app.buttons["navigation.menu.offline"].exists)
    app.navigationBars["Menu"].buttons["Close"].tap()

    app.terminate()
    app.launch()
    XCTAssertTrue(dock.waitForExistence(timeout: 10))
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "offline"])

    // Restore defaults for the next synthetic journey on this Simulator.
    try SettingsNavigation.open(in: app)
    app.buttons["settings.appearance-link"].tap()
    app.buttons["settings.tab-order"].tap()
    app.buttons["settings.tab-order.offline.pin"].tap()
    app.buttons["settings.tab-order.spaces.pin"].tap()
    app.buttons["settings.tab-order.save"].tap()
    app.buttons["settings.dock-appearance"].tap()
    app.buttons["settings.dock-appearance.opaque"].tap()
  }

  @MainActor
  private func assertDock(_ dock: XCUIElement, keys: [String], file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(dock.buttons.count, keys.count, file: file, line: line)
    let ordered = dock.buttons.allElementsBoundByIndex.sorted { $0.frame.midX < $1.frame.midX }
    XCTAssertEqual(
      ordered.map(\.identifier), keys.map { "navigation." + $0 }, file: file, line: line)
    for button in ordered {
      XCTAssertTrue(button.isHittable, file: file, line: line)
      XCTAssertGreaterThanOrEqual(button.frame.height, 44, file: file, line: line)
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
