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
      let list = app.collectionViews.matching(
        NSPredicate(format: "identifier IN %@", ["screen.offline", "offline.file-list"])
      ).firstMatch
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

      let panel = app.descendants(matching: .any)["offline.file-actions-panel"]
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      let removeAction = panel.buttons["offline.remove-download"]
      XCTAssertTrue(removeAction.waitForExistence(timeout: 5))
      if !removeAction.isHittable { list.swipeUp() }
      XCTAssertTrue(removeAction.isHittable)
      removeAction.tap()

      let confirmation = app.descendants(matching: .any)["offline.remove-download-confirmation"]
      XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
      XCTAssertTrue(confirmation.staticTexts["Remove downloaded file?"].exists)
      let confirm = confirmation.buttons["offline.confirm-remove-download"]
      let cancel = confirmation.buttons["Cancel"]
      let removalScreenshot = XCTAttachment(screenshot: app.screenshot())
      removalScreenshot.name = "offline-synthetic-actions-\(layout)-confirmation"
      removalScreenshot.lifetime = .keepAlways
      add(removalScreenshot)
      XCTAssertTrue(confirm.isEnabled)
      XCTAssertTrue(confirm.isHittable)
      XCTAssertTrue(cancel.isEnabled)
      XCTAssertTrue(cancel.isHittable)
      if dock.exists {
        XCTAssertLessThanOrEqual(confirm.frame.maxY, dock.frame.minY)
        XCTAssertLessThanOrEqual(cancel.frame.maxY, dock.frame.minY)
      }
      cancel.tap()
      let closed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == false"), object: confirmation)
      XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
      XCTAssertFalse(panel.exists)
      XCTAssertTrue(actions.isHittable)
      app.terminate()
    }
  }
}
