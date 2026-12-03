import XCTest

/// Ordinary sample-account admission and native error layout only. A denied
/// sample preview is not positive download, Quick Look or live-server evidence.
final class PreviewBoundaryJourneyTests: XCTestCase {
  @MainActor
  func testSamplePreviewExplainsServerRequirementWithoutSavingFiles() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light"]
    app.launch()
    defer { app.terminate() }
    let ids = ["documents", "photos", "project-plan", "travel-photo", "notes"]
    for id in ids {
      XCTAssertTrue(app.buttons["files.item.\(id)"].waitForExistence(timeout: 10))
    }
    let original = ids.map { app.buttons["files.item.\($0)"].label }
    let filter = app.textFields["files.search"].value as? String
    let file = app.buttons["files.item.project-plan"]
    XCTAssertTrue(file.isHittable)
    file.tap()
    let error = app.staticTexts["preview.error"]
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    let requirement = "These are sample files. Preview needs a connected server."
    XCTAssertEqual(error.label, requirement)
    XCTAssertFalse(app.navigationBars["Details"].exists)
    XCTAssertFalse(app.buttons["preview.cancel"].exists)
    XCTAssertFalse(app.buttons["app.retry-preview-cleanup"].exists)
    capture(app, stage: "file-tap-server-requirement")

    file.press(forDuration: 1)
    let preview = app.buttons["files.preview"]
    XCTAssertTrue(preview.waitForExistence(timeout: 5))
    XCTAssertTrue(preview.isHittable)
    capture(app, stage: "context-menu")
    preview.tap()
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertEqual(error.label, requirement)
    XCTAssertFalse(app.buttons["preview.cancel"].exists)
    XCTAssertFalse(app.buttons["app.retry-preview-cleanup"].exists)
    XCTAssertTrue(app.navigationBars["Personal"].exists)
    try restoreFirstFile(app, stage: "after-context-preview")
    XCTAssertEqual(ids.map { app.buttons["files.item.\($0)"].label }, original)
    XCTAssertEqual(app.textFields["files.search"].value as? String, filter)
    capture(app, stage: "server-requirement-files-unchanged")
    audit(app)

    // Details remains an explicit context action after the primary tap changes.
    file.press(forDuration: 1)
    let details = app.buttons["Details"]
    XCTAssertTrue(details.waitForExistence(timeout: 5))
    XCTAssertTrue(details.isHittable)
    details.tap()
    let detailsBar = app.navigationBars["Details"]
    XCTAssertTrue(detailsBar.waitForExistence(timeout: 5))
    capture(app, stage: "details-remains-available")
    detailsBar.buttons["Done"].tap()
    let closed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: detailsBar)
    XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
    XCTAssertTrue(app.navigationBars["Personal"].exists)
    try restoreFirstFile(app, stage: "after-details")
    XCTAssertEqual(ids.map { app.buttons["files.item.\($0)"].label }, original)
    XCTAssertEqual(app.textFields["files.search"].value as? String, filter)
    capture(app, stage: "details-closed-files-unchanged")
    try select("Offline", identifier: "navigation.offline", in: app)
    XCTAssertTrue(app.staticTexts["No files saved offline"].waitForExistence(timeout: 5))
    capture(app, stage: "offline-remains-empty")
    try select("Transfers", identifier: "navigation.transfers", in: app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "transfers-remain-empty")
  }

  @MainActor
  private func restoreFirstFile(_ app: XCUIApplication, stage: String) throws {
    enum NavigationError: Error { case firstRowUnavailable }
    let first = app.buttons["files.item.documents"]
    let query = app.textFields["files.search"]
    if first.exists, query.exists, query.isHittable { return }
    capture(app, stage: stage + "-before-viewport-restore")
    let list = app.collectionViews["files.list"]
    if list.exists {
      // Native context presentation can scroll Project into view and evict the
      // first lazy row. Restore it and the scrolling query before comparing state.
      for _ in 0..<4 {
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        let end = start.withOffset(CGVector(dx: 0, dy: min(96, list.frame.height / 4)))
        start.press(
          forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        if first.exists, query.exists, query.isHittable {
          capture(app, stage: stage + "-after-viewport-restore")
          return
        }
      }
    }
    capture(app, stage: stage + "-viewport-restore-failed")
    XCTFail("Documents and folder search did not return within four bounded scrolls.")
    throw NavigationError.firstRowUnavailable
  }

  @MainActor
  private func select(_ label: String, identifier: String, in app: XCUIApplication) throws {
    enum NavigationError: Error { case unavailableOrAmbiguous }
    let query = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ OR (elementType == %d AND label == %@)",
        identifier, XCUIElement.ElementType.button.rawValue, label))
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        query.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
      }, object: nil)
    let result = XCTWaiter.wait(for: [ready], timeout: 5)
    let controls = query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    guard result == .completed, let selected = controls.last,
      controls.allSatisfy({ $0.frame == selected.frame })
    else {
      capture(app, stage: "navigation-unavailable")
      XCTFail("No unique hittable \(label) destination.")
      throw NavigationError.unavailableOrAmbiguous
    }
    selected.tap()
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    let provenance = XCTAttachment(
      string: """
        mode=ordinary Debug synthetic sample account; IOS-001
        launch arguments=\(app.launchArguments.joined(separator: " "))
        stage=\(stage)
        sample preview admission/error layout only
        no credential, download, temporary-file, Quick Look or live-server acceptance
        """)
    provenance.name = "preview-boundary-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "light-preview-boundary-\(stage)-sample-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "preview-boundary-\(stage)-hierarchy-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  private func audit(_ app: XCUIApplication) {
    let previous = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previous }
    var capturedIssue = false
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        let attachment = XCTAttachment(
          string: """
            Synthetic sample preview boundary
            Type: \(issue.auditType)
            Summary: \(issue.compactDescription)
            Details: \(issue.detailedDescription)
            Identifier: \(issue.element?.identifier ?? "none")
            Label: \(issue.element?.label ?? "none")
            Frame: \(String(describing: issue.element?.frame))
            """)
        attachment.name = "preview-boundary-accessibility-issue-synthetic"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        if !capturedIssue {
          capturedIssue = true
          self.capture(app, stage: "accessibility-issue")
        }
        return false
      }
    } catch {
      XCTFail("The strict sample preview accessibility audit failed.")
    }
  }
}
