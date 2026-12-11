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
      let list = app.collectionViews["offline.file-list"]
      let dock = app.descendants(matching: .any)["navigation.dock"]
      let hittable = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
      let ready = XCTNSPredicateExpectation(predicate: hittable, object: actions)
      if XCTWaiter.wait(for: [ready], timeout: 3) != .completed, list.exists {
        let bottom = dock.exists ? min(list.frame.maxY, dock.frame.minY) : list.frame.maxY
        if actions.frame.maxY > bottom {
          list.swipeUp()
          let visible = XCTNSPredicateExpectation(predicate: hittable, object: actions)
          _ = XCTWaiter.wait(for: [visible], timeout: 3)
        }
      }
      if !actions.isHittable {
        let listFrame = list.exists ? list.frame : .null
        let dockFrame = dock.exists ? dock.frame : .null
        let details = XCTAttachment(
          string: """
            Offline layout: \(layout)
            Actions: \(actions.frame), enabled: \(actions.isEnabled)
            Layout control: \(layoutButton.frame), hittable: \(layoutButton.isHittable)
            List: \(listFrame), dock: \(dockFrame)
            \(app.debugDescription)
            """)
        details.name = "offline-synthetic-actions-\(layout)-unavailable"
        details.lifetime = .keepAlways
        add(details)
      }
      let screenshot = XCTAttachment(screenshot: app.screenshot())
      screenshot.name = "offline-synthetic-actions-\(layout)"
      screenshot.lifetime = .keepAlways
      add(screenshot)
      XCTAssertTrue(actions.isHittable)
      XCTAssertEqual(actions.label, "Actions for Project plan.pdf")
      actions.tap()

      let removeAction = app.buttons["Remove download"]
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
