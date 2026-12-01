import XCTest

/// Isolates native Menu/sheet navigation; does not replace Favorites acceptance.
final class MenuSheetProbeTests: XCTestCase {
  @MainActor
  func testNativeMenuOpensAndClosesReferenceSheet() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-accessibility-probe", "menuSheet",
    ]
    app.launch()
    defer { app.terminate() }
    XCTAssertTrue(app.navigationBars["Personal"].waitForExistence(timeout: 5))
    capture(app, stage: "before-menu")
    try FilesToolbarNavigation.openViewAndHistory(in: app)
    capture(app, stage: "menu-open")
    let entry = app.buttons["files.favorites"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    XCTAssertTrue(entry.isHittable)
    entry.tap()
    XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Menu reference sheet"].exists)
    capture(app, stage: "sheet-open")
    let close = app.buttons["favorites.close"]
    XCTAssertTrue(close.isHittable)
    close.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: close)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(app.navigationBars["Personal"].exists)
    XCTAssertTrue(app.staticTexts["Menu reference body"].exists)
    capture(app, stage: "sheet-closed")
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    let image = XCTAttachment(screenshot: app.screenshot())
    image.name = "menu-sheet-reference-\(stage)-synthetic"
    image.lifetime = .keepAlways
    add(image)
    let tree = XCTAttachment(string: app.debugDescription)
    tree.name = "menu-sheet-reference-\(stage)-hierarchy-synthetic"
    tree.lifetime = .keepAlways
    add(tree)
  }
}
