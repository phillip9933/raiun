import XCTest

/// Covers the ordinary Debug sample-account boundary and native layout only.
/// This does not establish positive Sharing protocol or live-server acceptance.
final class SharingJourneyTests: XCTestCase {
  @MainActor
  func testSampleSharingExplainsServerRequirementAndClosesWithoutChangingFiles() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light"]
    app.launch()
    defer { app.terminate() }

    let itemIDs = ["documents", "photos", "project-plan", "travel-photo", "notes"]
    for id in itemIDs {
      XCTAssertTrue(app.buttons["files.item.\(id)"].waitForExistence(timeout: 10), id)
    }
    XCTAssertTrue(app.navigationBars["Personal"].exists)
    let originalLabels = itemIDs.map { app.buttons["files.item.\($0)"].label }
    let originalFilter = app.textFields["files.search"].value as? String
    capture(app, stage: "personal-before-sharing")

    let file = app.buttons["files.item.project-plan"]
    XCTAssertTrue(file.isHittable)
    file.press(forDuration: 1)
    let entry = app.buttons["Sharing"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    XCTAssertTrue(entry.isHittable)
    capture(app, stage: "project-plan-context-menu")
    entry.tap()
    XCTAssertTrue(app.navigationBars["Sharing"].waitForExistence(timeout: 5))
    let requirement = "These are sample files. Sharing needs a connected server."
    let error = app.staticTexts["sharing.error"]
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertTrue(error.label.contains(requirement) || app.staticTexts[requirement].exists)
    XCTAssertFalse(app.buttons["Try again"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["sharing.empty"].exists)
    XCTAssertFalse(app.staticTexts["No shares reported for this item."].exists)
    XCTAssertFalse(app.staticTexts["Reported shares"].exists)
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
    capture(app, stage: "sample-server-requirement")
    audit(app, stage: "sample-server-requirement")

    let close = app.buttons["sharing.close"]
    XCTAssertTrue(close.exists)
    XCTAssertTrue(close.isHittable)
    close.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: close)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(app.navigationBars["Personal"].waitForExistence(timeout: 5))
    for id in itemIDs {
      XCTAssertTrue(app.buttons["files.item.\(id)"].exists, id)
    }
    XCTAssertEqual(itemIDs.map { app.buttons["files.item.\($0)"].label }, originalLabels)
    XCTAssertEqual(app.textFields["files.search"].value as? String, originalFilter)
    capture(app, stage: "personal-unchanged-after-close")

    try selectTransfers(app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "transfers-remain-empty")
  }

  @MainActor
  private func selectTransfers(_ app: XCUIApplication) throws {
    enum NavigationError: Error { case unavailableOrAmbiguous }
    let query = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ OR (elementType == %d AND label == %@)",
        "navigation.transfers", XCUIElement.ElementType.button.rawValue, "Transfers"))
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        query.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
      }, object: nil)
    let state = XCTWaiter.wait(for: [ready], timeout: 5)
    let controls = query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    guard state == .completed, let selected = controls.last,
      controls.allSatisfy({ $0.frame == selected.frame })
    else {
      capture(app, stage: "transfers-navigation-unavailable")
      XCTFail("No unique hittable Transfers destination.")
      throw NavigationError.unavailableOrAmbiguous
    }
    selected.tap()
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    XCTAssertEqual(app.launchArguments, ["--ui-testing", "--ui-theme", "light"])
    let provenance = XCTAttachment(
      string: """
        mode=ordinary Debug synthetic sample account; IOS-001
        launch arguments=\(app.launchArguments.joined(separator: " "))
        stage=\(stage)
        Sharing sample/server boundary and native layout only
        no positive share inventory, response fixture or additional test override
        no live account, credentials, file delivery or mutation acceptance
        """)
    provenance.name = "sharing-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "light-sharing-\(stage)-sample-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "light-sharing-\(stage)-hierarchy-sample-synthetic"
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
          Synthetic Sharing sample boundary: \(stage)
          Type: \(issue.auditType)
          Summary: \(issue.compactDescription)
          Details: \(issue.detailedDescription)
          Element identifier: \(element?.identifier ?? "none")
          Element label: \(element?.label ?? "none")
          Element frame: \(String(describing: element?.frame))
          """
        let attachment = XCTAttachment(string: details)
        attachment.name = "sharing-\(stage)-accessibility-issue-synthetic"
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
      XCTFail("The strict synthetic Sharing accessibility audit failed at \(stage).")
    }
  }
}
