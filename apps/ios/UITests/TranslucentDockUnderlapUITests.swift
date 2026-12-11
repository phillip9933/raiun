import XCTest

final class TranslucentDockUnderlapUITests: XCTestCase {
  @MainActor
  func testBaselineGlassDockLaunchesWithOrdinarySyntheticFiles() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "dark", "-compactDockAppearance", "glass",
    ]
    app.launch()
    defer { app.terminate() }

    let list = app.collectionViews["files.list"]
    let dock = app.descendants(matching: .any)["navigation.dock"]
    XCTAssertTrue(list.waitForExistence(timeout: 12))
    XCTAssertTrue(dock.waitForExistence(timeout: 6))
    XCTAssertTrue(app.buttons["files.item.documents"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["files.item.project-plan"].exists)
  }

  @MainActor
  func testGlassDockViewportAndLastRowWithoutAnActiveTransfer() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "dark", "--ui-dock-underlap-test", "-compactDockAppearance",
      "glass",
    ]
    app.launch()
    defer { app.terminate() }

    let list = app.collectionViews["files.list"]
    let dock = app.descendants(matching: .any)["navigation.dock"]
    let add = app.buttons["files.add"]
    XCTAssertTrue(list.waitForExistence(timeout: 12))
    XCTAssertTrue(dock.waitForExistence(timeout: 6))
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    capture(app, "no-transfer-initial", list: list, dock: dock, summary: add)
    XCTAssertTrue(list.frame.intersects(dock.frame))
    XCTAssertLessThanOrEqual(add.frame.maxY, dock.frame.minY)

    let rows = list.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "files.item.dock-underlap-"))
    let actions = list.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "files.actions.dock-underlap-"))
    let last = app.buttons["files.item.dock-underlap-23"]
    list.swipeUp()
    checkExposed(rows, above: add.frame.minY, viewport: list.frame)
    checkExposed(actions, above: add.frame.minY, viewport: list.frame)
    for _ in 0..<6 where !last.exists || !last.isHittable || last.frame.maxY > add.frame.minY {
      list.swipeUp()
    }

    capture(app, "no-transfer-last-row", list: list, dock: dock, summary: add)
    XCTAssertTrue(last.exists && last.isHittable)
    XCTAssertTrue(list.frame.contains(last.frame))
    XCTAssertLessThanOrEqual(last.frame.maxY, add.frame.minY)
    XCTAssertTrue(app.buttons["files.actions.dock-underlap-23"].isHittable)
  }

  @MainActor
  func testGlassDockShowsTheScrollViewportAndKeepsItsRowsReachable() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "dark", "--ui-storm-transfers-test", "--ui-dock-underlap-test",
      "-compactDockAppearance", "glass",
    ]
    app.launch()
    defer { app.terminate() }

    let list = app.collectionViews["files.list"]
    let dock = app.descendants(matching: .any)["navigation.dock"]
    let summary = app.buttons["files.active-transfer-summary"]
    XCTAssertTrue(list.waitForExistence(timeout: 12))
    XCTAssertTrue(dock.waitForExistence(timeout: 6))
    XCTAssertTrue(list.frame.intersects(dock.frame), "The viewport must extend under the dock.")
    XCTAssertTrue(summary.waitForExistence(timeout: 5))
    XCTAssertEqual(summary.value as? String, "25%")
    capture(app, "initial", list: list, dock: dock, summary: summary)
    XCTAssertTrue(list.frame.intersects(summary.frame))
    try NavigationJourney.requirePinned("personal", in: app)

    let rows = list.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "files.item.dock-underlap-"))
    let actions = list.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "files.actions.dock-underlap-"))
    for _ in 0..<2 {
      list.swipeUp()
      checkExposed(rows, above: summary.frame.minY, viewport: list.frame)
      checkExposed(actions, above: summary.frame.minY, viewport: list.frame)
    }
    capture(app, "scroll", list: list, dock: dock, summary: summary)

    let last = app.buttons["files.item.dock-underlap-23"]
    for _ in 0..<6 where !last.exists || !last.isHittable || last.frame.maxY > summary.frame.minY {
      list.swipeUp()
    }
    XCTAssertTrue(last.exists)
    XCTAssertTrue(last.isHittable)
    XCTAssertTrue(list.frame.contains(last.frame))
    XCTAssertLessThanOrEqual(last.frame.maxY, summary.frame.minY)
    capture(app, "last-row", list: list, dock: dock, summary: summary)

    let lastActions = app.buttons["files.actions.dock-underlap-23"]
    XCTAssertEqual(app.buttons.matching(identifier: "files.actions.dock-underlap-23").count, 1)
    XCTAssertTrue(lastActions.isHittable)
    lastActions.tap()
    let actionList = app.scrollViews["files.actions.options"]
    XCTAssertTrue(actionList.waitForExistence(timeout: 5))
    let cancelActions = app.buttons["files.actions.cancel"]
    XCTAssertTrue(cancelActions.isHittable)
    cancelActions.tap()
    XCTAssertTrue(actionList.waitForNonExistence(timeout: 5))
    XCTAssertTrue(last.isHittable)

    tapCenter(summary, in: app)
    let transfers = app.buttons["files.open-transfers"]
    XCTAssertTrue(transfers.waitForExistence(timeout: 5))
    checkExposed(rows, above: summary.frame.minY, viewport: list.frame)
    checkExposed(actions, above: summary.frame.minY, viewport: list.frame)
    XCTAssertTrue(transfers.isHittable)
    transfers.tap()
    XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 5))
    XCTAssertFalse(summary.exists)
    try NavigationJourney.open("personal", in: app)
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertTrue(summary.waitForExistence(timeout: 5))
  }

  @MainActor
  private func checkExposed(_ query: XCUIElementQuery, above edge: CGFloat, viewport: CGRect) {
    let visible = query.allElementsBoundByIndex.filter { viewport.intersects($0.frame) }
    XCTAssertFalse(visible.isEmpty, "The Files list must retain accessible rows while scrolling.")
    for element in visible {
      XCTAssertLessThanOrEqual(element.frame.maxY, edge, "A covered file action stayed exposed.")
    }
    XCTAssertTrue(
      visible.contains { viewport.contains($0.frame) && $0.isHittable },
      "At least one fully visible file control must remain tappable.")
  }

  @MainActor
  private func tapCenter(_ element: XCUIElement, in app: XCUIApplication) {
    XCTAssertTrue(element.exists)
    let frame = element.frame
    let screen = app.frame
    XCTAssertTrue(screen.contains(frame))
    app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
      .withOffset(CGVector(dx: frame.midX - screen.minX, dy: frame.midY - screen.minY))
      .tap()
  }

  @MainActor
  private func capture(
    _ app: XCUIApplication, _ stage: String, list: XCUIElement, dock: XCUIElement,
    summary: XCUIElement
  ) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "synthetic-dock-underlap-\(stage)"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let geometry = XCTAttachment(
      string: "List \(list.frame) Dock \(dock.frame) Foreground control \(summary.frame)")
    geometry.name = "synthetic-dock-underlap-\(stage)-frames"
    geometry.lifetime = .keepAlways
    add(geometry)
  }
}
