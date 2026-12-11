import XCTest

/// Exercises the ordinary sample boundary and the read-only populated layout.
final class FavoritesJourneyTests: XCTestCase {
  @MainActor
  func testSampleFavoritesExplainsServerRequirementAndClosesWithoutChangingFiles() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics"]
    app.launch()
    defer { app.terminate() }

    let itemIDs = ["documents", "photos", "project-plan", "travel-photo", "notes"]
    for id in itemIDs {
      XCTAssertTrue(app.buttons["files.item.\(id)"].waitForExistence(timeout: 10), id)
    }
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    let originalLabels = itemIDs.map { app.buttons["files.item.\($0)"].label }
    let originalFilter = FilesToolbarNavigation.folderSearchValue(in: app)
    capture(app, stage: "personal-before-favorites")

    try FilesToolbarNavigation.openViewAndHistory(in: app)
    capture(app, stage: "view-and-history-before-favorites")

    let entry = app.buttons["files.favorites"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    XCTAssertTrue(entry.isHittable)
    entry.tap()
    XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 5))
    let requirement = "These are sample files. Favorites needs a connected server."
    let error = app.staticTexts["favorites.error"]
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertTrue(error.label.contains(requirement) || app.staticTexts[requirement].exists)
    if FilesBrowserChrome.isCompact(in: app) {
      XCTAssertFalse(app.staticTexts["Alex Morgan"].exists)
      XCTAssertFalse(app.staticTexts["Server: cloud.example.invalid"].exists)
    }
    XCTAssertFalse(app.staticTexts["Favorites has not been checked yet."].exists)
    XCTAssertFalse(app.descendants(matching: .any)["favorites.empty"].exists)
    XCTAssertFalse(app.staticTexts["Show in folder"].exists)
    capture(app, stage: "sample-server-requirement")
    audit(app, stage: "sample-server-requirement")

    let close = app.buttons["favorites.close"]
    XCTAssertTrue(close.exists)
    XCTAssertTrue(close.isHittable)
    close.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: close)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Personal", in: app, timeout: 5))
    for id in itemIDs {
      XCTAssertTrue(app.buttons["files.item.\(id)"].exists, id)
    }
    XCTAssertEqual(itemIDs.map { app.buttons["files.item.\($0)"].label }, originalLabels)
    XCTAssertEqual(FilesToolbarNavigation.folderSearchValue(in: app), originalFilter)
    capture(app, stage: "personal-unchanged-after-close")

    try NavigationJourney.open("transfers", in: app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "transfers-remain-empty")
  }

  @MainActor
  func testPopulatedFavoritesListRowActions() throws {
    try checkPopulatedFavoritesRowActions(layout: "list", nextLayout: "Condensed list")
  }

  @MainActor
  func testPopulatedFavoritesGridRowActions() throws {
    try checkPopulatedFavoritesRowActions(layout: "tiles", nextLayout: "Detailed list")
  }

  @MainActor
  private func checkPopulatedFavoritesRowActions(layout: String, nextLayout: String) throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-favorites-layout-test", "--ui-theme", "light",
      "--ui-lock-window-diagnostics", "-AppleLanguages", "(en)", "-browserFileLayout", layout,
    ]
    app.launch()
    defer { app.terminate() }

    try NavigationJourney.open("favorites", in: app)
    let title = app.staticTexts["Autumn in Kyoto.jpg"]
    XCTAssertTrue(title.waitForExistence(timeout: 8))
    let layoutButton = app.buttons["favorites.view-toggle"]
    XCTAssertTrue(layoutButton.waitForExistence(timeout: 5))
    let stage = "favorites-populated-\(layout)"
    capturePopulatedFavorites(app, stage: "\(stage)-before-actions")
    XCTAssertTrue(layoutButton.isHittable && layoutButton.isEnabled)
    XCTAssertEqual(layoutButton.label, nextLayout)
    XCTAssertTrue(app.buttons["favorites.refresh"].isHittable)
    XCTAssertTrue(app.buttons["favorites.sort"].isHittable)

    let actions = app.buttons.matching(identifier: "favorites.row.actions")
      .matching(NSPredicate(format: "label == %@", "Actions for Autumn in Kyoto.jpg")).firstMatch
    XCTAssertTrue(actions.waitForExistence(timeout: 5))
    XCTAssertTrue(actions.isHittable && actions.isEnabled)
    XCTAssertGreaterThanOrEqual(actions.frame.width, 44)
    XCTAssertGreaterThanOrEqual(actions.frame.height, 44)
    actions.tap()

    // Preserve the first post-tap screen even if the panel or cover changes before the wait ends.
    capturePopulatedFavorites(app, stage: "\(stage)-after-tap")
    let panel = app.descendants(matching: .any)["favorites.row.actions-panel"]
    let remove = panel.buttons["Remove from Favorites"]
    let opening = app.staticTexts["Opening Raiun"]
    let preparing = app.staticTexts["Preparing protected app data…"]
    let outcome = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in remove.exists || opening.exists || preparing.exists },
      object: app)
    _ = XCTWaiter.wait(for: [outcome], timeout: 5)
    capturePopulatedFavorites(app, stage: "\(stage)-panel-or-cover")
    XCTAssertFalse(opening.exists || preparing.exists, "Protected-data cover opened after Actions.")
    XCTAssertTrue(remove.exists, "The inline panel did not expose Remove from Favorites.")
    XCTAssertFalse(remove.isEnabled, "The read-only fixture must keep Remove disabled.")
    XCTAssertTrue(title.exists)
    let close = panel.buttons["Close actions"]
    XCTAssertTrue(close.exists && close.isHittable && close.isEnabled)
    close.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: panel)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(title.exists)
    XCTAssertTrue(actions.isHittable && actions.isEnabled)
    XCTAssertFalse(opening.exists || preparing.exists, "Protected-data cover opened after closing.")
    capturePopulatedFavorites(app, stage: "\(stage)-after-close")
  }

  @MainActor
  private func capturePopulatedFavorites(_ app: XCUIApplication, stage: String) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = stage
    screenshot.lifetime = .keepAlways
    add(screenshot)

    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "\(stage)-hierarchy"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    XCTAssertEqual(
      app.launchArguments, ["--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics"])
    let provenance = XCTAttachment(
      string: """
        mode=ordinary Debug synthetic sample account; IOS-001
        launch arguments=\(app.launchArguments.joined(separator: " "))
        stage=\(stage)
        Favorites sample/server boundary and native layout only
        no positive Favorites response fixture or additional test override
        no live account, credentials, file delivery or mutation acceptance
        """)
    provenance.name = "favorites-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "light-favorites-\(stage)-sample-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "light-favorites-\(stage)-hierarchy-sample-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  private func audit(_ app: XCUIApplication, stage: String) {
    let previousFailureBehavior = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previousFailureBehavior }
    var capturedIssue = false
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        let element = issue.element
        let details = """
          Synthetic Favorites sample boundary: \(stage)
          Type: \(issue.auditType)
          Summary: \(issue.compactDescription)
          Details: \(issue.detailedDescription)
          Element identifier: \(element?.identifier ?? "none")
          Element label: \(element?.label ?? "none")
          Element frame: \(String(describing: element?.frame))
          """
        let attachment = XCTAttachment(string: details)
        attachment.name = "favorites-\(stage)-accessibility-issue-synthetic"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        if !capturedIssue {
          capturedIssue = true
          self.capture(app, stage: "\(stage)-accessibility-issue")
        }
        return false
      }
    } catch {
      // Keep every issue unaccepted and record the failure, then check that
      // closing the sheet still preserves Files and leaves Transfers empty.
      XCTFail("The strict synthetic Favorites accessibility audit failed at \(stage).")
    }
  }
}
