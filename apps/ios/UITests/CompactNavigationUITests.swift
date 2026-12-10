import CoreGraphics
import XCTest

final class CompactNavigationUITests: XCTestCase {
  @MainActor
  func testFilesShowsSearchSortAndViewControlsAboveTheList() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let query = app.textFields["files.search"]
    let sort = app.buttons["files.folder-sort"]
    let view = app.buttons["files.view-toggle"]
    let history = app.buttons["files.view-history"]
    let list = app.collectionViews["files.list"]
    XCTAssertTrue(query.waitForExistence(timeout: 5))
    for element in [sort, view, history] {
      XCTAssertTrue(element.isHittable)
      XCTAssertLessThanOrEqual(query.frame.maxY, element.frame.minY)
    }
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertLessThanOrEqual(view.frame.maxY, list.frame.minY)
    capture(app, name: "storm-personal-search-and-folder-controls")

    view.tap()
    XCTAssertEqual(view.value as? String, "Condensed list")
    XCTAssertTrue(list.exists)
    capture(app, name: "storm-personal-condensed-list")
    view.tap()
    XCTAssertTrue(app.scrollViews["files.grid"].waitForExistence(timeout: 5))
    XCTAssertTrue(query.isHittable)
    view.tap()
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertEqual(view.value as? String, "Detailed list")
    let last = app.buttons["files.item.notes"]
    XCTAssertTrue(FilesReachability.reveal(last, in: list, app: app))
    XCTAssertLessThanOrEqual(last.frame.maxY, NavigationObstructions.bottomFrame(in: app).minY)
  }

  @MainActor
  func testMenuOpensFromTheLeadingEdgeAndClosesWithItsOwnControl() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let menu = app.buttons["navigation.menu"]
    let close = app.buttons["navigation.drawer.close"]
    let settings = app.buttons["navigation.settings"]
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.016, dy: 0.52))
    let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.63, dy: 0.52))
    XCTAssertTrue(menu.isHittable)
    start.press(forDuration: 0.08, thenDragTo: end)
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    XCTAssertTrue(settings.isHittable)
    XCTAssertFalse(menu.isHittable)
    XCTAssertLessThan(settings.frame.midX, app.frame.midX)
    XCTAssertGreaterThan(
      settings.frame.minY, app.buttons["navigation.menu.transfers"].frame.maxY)
    XCTAssertTrue(app.staticTexts["Personal storage"].exists)
    capture(app, name: "storm-leading-navigation-drawer")
    close.tap()
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    XCTAssertTrue(menu.isHittable)
    XCTAssertFalse(settings.exists)
  }

  @MainActor
  func testSpacesFailureShowsRefreshAndDrawerStillOpensFromTheEdge() {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-space-discovery-failure"])
    defer { app.terminate() }
    let refresh = app.buttons["files.locations.refresh"]
    XCTAssertTrue(refresh.waitForExistence(timeout: 5))
    XCTAssertTrue(refresh.isHittable)
    XCTAssertTrue(app.staticTexts["Couldn't load Spaces"].exists)
    XCTAssertFalse(app.staticTexts["No Spaces available"].exists)
    guard app.descendants(matching: .any)["navigation.dock"].exists else { return }

    let close = app.buttons["navigation.drawer.close"]
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.52))
    let vertical = app.coordinate(withNormalizedOffset: CGVector(dx: 0.026, dy: 0.82))
    let inward = app.coordinate(withNormalizedOffset: CGVector(dx: 0.63, dy: 0.52))
    start.press(forDuration: 0.08, thenDragTo: vertical)
    XCTAssertFalse(close.exists)
    start.press(forDuration: 0.08, thenDragTo: inward)
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    close.tap()
    XCTAssertTrue(refresh.isHittable)
  }

  @MainActor
  func testSampleSharesDoesNotAdmitAccountInventory() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }

    try NavigationJourney.open("shares", in: app)
    XCTAssertTrue(app.navigationBars["Shares"].waitForExistence(timeout: 5))
    for category in ["received", "outgoing", "links"] {
      let button = app.buttons["shares.category.\(category)"]
      XCTAssertTrue(button.waitForExistence(timeout: 5))
      XCTAssertFalse(button.isEnabled)
    }
    XCTAssertFalse(app.descendants(matching: .any)["shares.inventory.outgoing"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["shares.inventory.links"].exists)
    XCTAssertFalse(app.buttons["shares.inventory.refresh"].exists)
  }

  @MainActor
  func testCancelKeepsTheCurrentPinsAndTheDockHasRoomForAllFive() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let dock = app.descendants(matching: .any)["navigation.dock"]
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "spaces"])
    capture(app, name: "storm-five-dock-items")
    try openAppearance(in: app)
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
  }

  @MainActor
  func testSavedPinsSurviveLaunchAndUnpinnedDestinationsStayInMenu() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    let dock = app.descendants(matching: .any)["navigation.dock"]
    try openAppearance(in: app)
    changePins(in: app, remove: "spaces", add: "offline")
    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "offline"])
    let menu = app.buttons["navigation.menu"]
    XCTAssertTrue(menu.isHittable)
    menu.tap()
    XCTAssertTrue(app.buttons["navigation.menu.spaces"].isHittable)
    XCTAssertTrue(app.buttons["navigation.menu.transfers"].isHittable)
    XCTAssertTrue(app.buttons["navigation.settings"].isHittable)
    XCTAssertFalse(app.buttons["navigation.menu.offline"].exists)

    app.terminate()
    app.launch()
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "offline"])

    // Restore the initial pins for other synthetic journeys on this Simulator.
    try openAppearance(in: app)
    changePins(in: app, remove: "offline", add: "spaces")
  }

  @MainActor
  func testDockAppearanceChoicePersists() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    try openAppearance(in: app)
    app.buttons["settings.dock-appearance"].tap()
    let blur = app.buttons["settings.dock-appearance.blurred"]
    XCTAssertTrue(blur.waitForExistence(timeout: 5))
    blur.tap()
    XCTAssertTrue(blur.isSelected)
    app.navigationBars["Dock appearance"].buttons["Appearance"].tap()
    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()
    capture(app, name: "storm-blurred-custom-dock")

    try openAppearance(in: app)
    app.buttons["settings.dock-appearance"].tap()
    XCTAssertTrue(blur.waitForExistence(timeout: 5))
    XCTAssertTrue(blur.isSelected)
    let opaque = app.buttons["settings.dock-appearance.opaque"]
    opaque.tap()
    XCTAssertTrue(opaque.isSelected)
  }

  @MainActor
  func testColorPaletteSavePersistsAndCancelKeepsTheSavedPalette() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    try openAppearance(in: app)
    let palette = app.buttons["settings.color-palette"]
    let appearance = app.collectionViews["screen.appearance"]
    for _ in 0..<3 where !palette.isHittable { appearance.swipeUp() }
    XCTAssertTrue(palette.isHittable)
    palette.tap()

    let ocean = app.buttons["settings.palette.ocean"]
    XCTAssertTrue(ocean.waitForExistence(timeout: 5))
    ocean.tap()
    XCTAssertTrue(ocean.isSelected)
    app.buttons["settings.palette.save"].tap()

    app.terminate()
    app.launch()
    try openAppearance(in: app)
    for _ in 0..<3 where !palette.isHittable { appearance.swipeUp() }
    XCTAssertTrue(palette.isHittable)
    XCTAssertEqual(palette.value as? String, "Ocean")
    palette.tap()
    let forest = app.buttons["settings.palette.forest"]
    XCTAssertTrue(forest.waitForExistence(timeout: 5))
    forest.tap()
    XCTAssertTrue(forest.isSelected)
    app.buttons["settings.palette.cancel"].tap()
    XCTAssertTrue(palette.waitForExistence(timeout: 5))
    XCTAssertEqual(palette.value as? String, "Ocean")

    palette.tap()
    XCTAssertTrue(ocean.waitForExistence(timeout: 5))
    XCTAssertTrue(ocean.isSelected)
    capture(app, name: "ocean-palette-restored")
    app.buttons["settings.palette.storm"].tap()
    app.buttons["settings.palette.save"].tap()
  }

  @MainActor
  private func launch(extraArguments: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark"] + extraArguments
    app.launch()
    return app
  }

  @MainActor
  private func checkSidebarIfPresent(_ app: XCUIApplication) throws -> Bool {
    let personal = app.descendants(matching: .any)["navigation.personal"]
    XCTAssertTrue(personal.waitForExistence(timeout: 10))
    guard !app.descendants(matching: .any)["navigation.dock"].exists else { return false }
    let expected = ["recents", "favorites", "personal", "shares", "spaces", "offline", "transfers"]
    for key in expected {
      XCTAssertTrue(app.descendants(matching: .any)["navigation." + key].exists)
    }
    try openAppearance(in: app)
    XCTAssertFalse(app.buttons["settings.tab-order"].exists)
    XCTAssertFalse(app.buttons["settings.dock-appearance"].exists)
    return true
  }

  @MainActor
  private func openAppearance(in app: XCUIApplication) throws {
    try NavigationJourney.open("settings", in: app)
    let row = app.buttons["settings.appearance-link"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    XCTAssertTrue(row.isHittable)
    row.tap()
  }

  @MainActor
  private func changePins(in app: XCUIApplication, remove: String, add: String) {
    app.buttons["settings.tab-order"].tap()
    let removePin = app.buttons["settings.tab-order.\(remove).pin"]
    let addPin = app.buttons["settings.tab-order.\(add).pin"]
    XCTAssertTrue(removePin.waitForExistence(timeout: 5))
    removePin.tap()
    XCTAssertTrue(addPin.isHittable)
    addPin.tap()
    app.buttons["settings.tab-order.save"].tap()
  }

  @MainActor
  private func assertDock(
    _ dock: XCUIElement, keys: [String], file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertTrue(dock.waitForExistence(timeout: 10), file: file, line: line)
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
