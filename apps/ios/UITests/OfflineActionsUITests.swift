import XCTest

final class OfflineActionsUITests: XCTestCase {
  @MainActor
  func testSavedDownloadActionsAreVisibleInListAndGrid() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    defer { app.terminate() }

    for (layout, layoutLabel) in [("list", "Detailed list"), ("tiles", "Grid view")] {
      app.launchArguments = [
        "--ui-testing", "--ui-offline-actions", "-AppleLanguages", "(en)",
        "-browserFileLayout", layout,
      ]
      app.launch()
      try NavigationJourney.open("offline", in: app)
      let layoutButton = app.buttons["offline.layout"]
      XCTAssertTrue(layoutButton.waitForExistence(timeout: 8))
      XCTAssertEqual(layoutButton.value as? String, layoutLabel)

      let actions = app.buttons["offline.item-actions.offline-project-plan"]
      XCTAssertTrue(actions.waitForExistence(timeout: 8))
      XCTAssertTrue(actions.isHittable)
      XCTAssertEqual(actions.label, "Actions for Project plan.pdf")
      let screenshot = XCTAttachment(screenshot: app.screenshot())
      screenshot.name = "offline-synthetic-actions-\(layout)"
      screenshot.lifetime = .keepAlways
      add(screenshot)
      actions.tap()

      let removeAction = app.buttons["offline.remove-download"]
      XCTAssertTrue(removeAction.waitForExistence(timeout: 5))
      removeAction.tap()

      let confirmation = app.staticTexts["Remove downloaded file?"]
      XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
      let cancel = app.buttons["Cancel"]
      if cancel.exists {
        cancel.tap()
      } else {
        // A regular-width confirmation may use a popover without a Cancel button.
        app.navigationBars["Offline"].tap()
      }
      let closed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == false"), object: confirmation)
      XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
      XCTAssertTrue(actions.isHittable)
      app.terminate()
    }
  }
}
