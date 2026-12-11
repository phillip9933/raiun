import UIKit
import XCTest

/// Ordinary sample-account admission and native error layout only. A denied
/// sample preview is not positive download, Quick Look or live-server evidence.
final class PreviewBoundaryJourneyTests: XCTestCase {
  @MainActor
  func testFileDetailsShowsListedLocationAndType() {
    assertFileDetails(showSize: true, showModified: true)
  }

  @MainActor
  func testFileDetailsHidesOnlySizeWhenDisabled() {
    assertFileDetails(showSize: false, showModified: true)
  }

  @MainActor
  func testFileDetailsHidesOnlyModifiedWhenDisabled() {
    assertFileDetails(showSize: true, showModified: false)
  }

  @MainActor
  private func assertFileDetails(showSize: Bool, showModified: Bool) {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics",
      "--ui-details-file-display-test",
      "-browserShowFileSize", showSize ? "YES" : "NO",
      "-browserShowModifiedDate", showModified ? "YES" : "NO",
    ]
    app.launch()
    defer { app.terminate() }

    let file = app.buttons["files.item.project-plan"]
    let list = app.collectionViews["files.list"]
    XCTAssertTrue(file.waitForExistence(timeout: 8))
    XCTAssertTrue(FilesReachability.reveal(file, in: list, app: app))
    let rowActions = app.buttons["files.actions.project-plan"]
    guard app.buttons.matching(identifier: "files.actions.project-plan").count == 1,
      rowActions.waitForExistence(timeout: 5), rowActions.isHittable
    else {
      capture(app, stage: "details-row-actions-unavailable")
      XCTFail("The unique synthetic file Actions control must be visible and hittable.")
      return
    }
    rowActions.tap()
    let actionList = app.scrollViews["files.actions.options"]
    guard actionList.waitForExistence(timeout: 5),
      app.scrollViews.matching(identifier: "files.actions.options").count == 1
    else {
      capture(app, stage: "details-actions-unavailable")
      XCTFail("The file Actions controls did not appear.")
      return
    }
    if app.descendants(matching: .any)["navigation.dock"].exists {
      XCTAssertTrue(app.staticTexts["files.actions.panel-title"].exists)
    } else {
      XCTAssertEqual(app.navigationBars.matching(identifier: "Actions").count, 1)
    }
    let details = actionList.buttons["Details"]
    guard actionList.buttons.matching(identifier: "Details").count == 1,
      details.waitForExistence(timeout: 5), details.isHittable
    else {
      capture(app, stage: "details-action-unavailable")
      XCTFail("The unique Details action must be visible and hittable.")
      return
    }
    details.tap()
    let detailsBar = app.navigationBars["Details"]
    guard detailsBar.waitForExistence(timeout: 5) else {
      capture(app, stage: "details-sheet-unavailable")
      XCTFail("The Details sheet did not appear from the explicit row actions.")
      return
    }
    assertListedDetails(in: app)
    let elements = app.descendants(matching: .any)
    XCTAssertEqual(elements["files.details.size-value"].exists, showSize)
    XCTAssertEqual(elements["files.details.modified-value"].exists, showModified)
    detailsBar.buttons["Done"].tap()
    XCTAssertTrue(detailsBar.waitForNonExistence(timeout: 5))
    XCTAssertTrue(file.exists)
  }

  @MainActor
  func testCompactFileActionsCanPreviewAndCancelWithoutCoveringFiles() throws {
    continueAfterFailure = false
    try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Requires a compact iPhone.")
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-lock-window-diagnostics"]
    app.launch()
    defer { app.terminate() }

    let dock = app.descendants(matching: .any)["navigation.dock"]
    XCTAssertTrue(dock.waitForExistence(timeout: 10))
    let file = app.buttons["files.item.project-plan"]
    let ellipsis = app.buttons["files.actions.project-plan"]
    XCTAssertTrue(file.waitForExistence(timeout: 5) && file.isHittable)
    XCTAssertTrue(file.label.contains("Project plan.pdf"))
    XCTAssertTrue(app.buttons["files.item.documents"].label.contains("Documents"))
    XCTAssertEqual(app.buttons["files.account-menu"].label, "Accounts")
    file.press(forDuration: 1)

    let panel = app.scrollViews["files.actions.options"]
    let cancel = app.buttons["files.actions.cancel"]
    let opened = panel.waitForExistence(timeout: 5)
    if !opened { capture(app, stage: "compact-long-press-panel-unavailable") }
    XCTAssertTrue(opened)
    XCTAssertTrue(cancel.isHittable)
    XCTAssertFalse(file.isHittable)
    XCTAssertFalse(
      app.staticTexts["preview.error"].exists, "Long press must not activate the file.")
    XCTAssertFalse(app.staticTexts["Opening Raiun"].exists)
    let image = XCTAttachment(screenshot: app.screenshot())
    image.name = "compact-files-hit-test-compact-file-actions-panel"
    image.lifetime = .keepAlways
    add(image)

    let preview = panel.buttons["Preview"]
    XCTAssertTrue(preview.isHittable)
    preview.tap()
    let error = app.staticTexts["preview.error"]
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertEqual(error.label, "These are sample files. Preview needs a connected server.")
    XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    XCTAssertTrue(file.isHittable)

    XCTAssertTrue(ellipsis.isHittable)
    ellipsis.tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    XCTAssertTrue(cancel.isHittable)
    cancel.tap()
    XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    XCTAssertTrue(file.isHittable)
    XCTAssertFalse(app.staticTexts["Opening Raiun"].exists)
  }

  @MainActor
  func testSamplePreviewExplainsServerRequirementWithoutSavingFiles() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics"]
    app.launch()
    defer { app.terminate() }
    let ids = ["documents", "photos", "project-plan", "travel-photo", "notes"]
    for id in ids {
      XCTAssertTrue(app.buttons["files.item.\(id)"].waitForExistence(timeout: 10))
    }
    let original = ids.map { app.buttons["files.item.\($0)"].label }
    let filter = FilesToolbarNavigation.folderSearchValue(in: app)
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
    if app.descendants(matching: .any)["navigation.dock"].exists {
      XCTAssertTrue(app.scrollViews["files.actions.options"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["files.actions.cancel"].isHittable)
      XCTAssertFalse(file.isHittable)
      XCTAssertFalse(app.staticTexts["Opening Raiun"].exists)
    }
    let previewCandidates = app.buttons.matching(
      NSPredicate(format: "identifier == %@ OR label == %@", "files.preview", "Preview"))
    let preview = previewCandidates.firstMatch
    guard preview.waitForExistence(timeout: 5), previewCandidates.count == 1, preview.isHittable
    else {
      capture(app, stage: "context-preview-unavailable")
      XCTFail("File actions must show one hittable Preview action.")
      return
    }
    capture(app, stage: "context-menu")
    preview.tap()
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertEqual(error.label, requirement)
    XCTAssertFalse(app.buttons["preview.cancel"].exists)
    XCTAssertFalse(app.buttons["app.retry-preview-cleanup"].exists)
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    try restoreFirstFile(app, stage: "after-context-preview")
    XCTAssertEqual(ids.map { app.buttons["files.item.\($0)"].label }, original)
    XCTAssertEqual(FilesToolbarNavigation.folderSearchValue(in: app), filter)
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
    assertListedDetails(in: app)
    capture(app, stage: "details-remains-available")
    detailsBar.buttons["Done"].tap()
    let closed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: detailsBar)
    let returned = XCTWaiter.wait(for: [closed], timeout: 5)
    if returned != .completed { capture(app, stage: "details-done-did-not-return") }
    XCTAssertEqual(returned, .completed)
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    try restoreFirstFile(app, stage: "after-details")
    XCTAssertEqual(ids.map { app.buttons["files.item.\($0)"].label }, original)
    XCTAssertEqual(FilesToolbarNavigation.folderSearchValue(in: app), filter)
    capture(app, stage: "details-closed-files-unchanged")
    try NavigationJourney.open("offline", in: app)
    XCTAssertTrue(app.staticTexts["No files saved offline"].waitForExistence(timeout: 5))
    capture(app, stage: "offline-remains-empty")
    try NavigationJourney.open("transfers", in: app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "transfers-remain-empty")
  }

  @MainActor
  private func assertListedDetails(in app: XCUIApplication) {
    let elements = app.descendants(matching: .any)
    let locations = elements.matching(identifier: "files.details.location-value")
    let fileTypes = elements.matching(identifier: "files.details.type-value")
    let location = locations.firstMatch
    let fileType = fileTypes.firstMatch
    XCTAssertTrue(location.waitForExistence(timeout: 3))
    XCTAssertTrue(fileType.waitForExistence(timeout: 3))
    XCTAssertEqual(locations.count, 1)
    XCTAssertEqual(fileTypes.count, 1)
    XCTAssertEqual(location.label, "Location")
    XCTAssertEqual(location.value as? String, "Personal")
    XCTAssertEqual(fileType.label, "File type")
    XCTAssertEqual(fileType.value as? String, "application/pdf")
  }

  @MainActor
  private func restoreFirstFile(_ app: XCUIApplication, stage: String) throws {
    enum NavigationError: Error { case firstRowUnavailable }
    let first = app.buttons["files.item.documents"]
    let search = app.buttons["files.search.toggle"]
    let query = app.textFields["files.search"]
    let control = search.exists ? search : query
    if first.exists, control.exists, control.isHittable { return }
    capture(app, stage: stage + "-before-viewport-restore")
    let list = app.collectionViews["files.list"]
    if list.exists {
      // Native context presentation can scroll Project into view and evict the
      // first lazy row. Restore it and the folder-search entry before comparing state.
      for _ in 0..<4 {
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        let end = start.withOffset(CGVector(dx: 0, dy: min(96, list.frame.height / 4)))
        start.press(
          forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        if first.exists, control.exists, control.isHittable {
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
