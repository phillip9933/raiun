import XCTest

/// Native search rendering and navigation over in-memory protocol responses.
/// These journeys never establish live-server, preview or mutation acceptance.
final class SearchJourneyTests: XCTestCase {
  @MainActor
  func testSearchResultsRestoreVerifiedPersonalFolderFromSpaces() throws {
    continueAfterFailure = false
    let app = launchSearchFixture()
    defer { app.terminate() }
    XCTAssertTrue(app.buttons["files.item.project-plan"].waitForExistence(timeout: 10))
    let back = app.buttons["Back"]
    XCTAssertTrue(back.waitForExistence(timeout: 5))
    back.tap()
    XCTAssertTrue(app.navigationBars["Files"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["files.item.project-plan"].exists)
    XCTAssertTrue(app.buttons["Personal"].exists)
    capture(app, stage: "spaces-before-search")

    let query = openSearch(app)
    query.tap()
    query.typeText("Project plan\n")
    waitForSearchSubmission(app, query: query, expected: "Project plan")
    let result = app.buttons.containing(.staticText, identifier: "Project plan.pdf")
      .containing(.staticText, identifier: "Show in folder").firstMatch
    XCTAssertTrue(result.waitForExistence(timeout: 10))
    XCTAssertTrue(result.isHittable)
    XCTAssertFalse(app.descendants(matching: .any)["search.account.error"].exists)
    capture(app, stage: "positive-results")
    audit(app, stage: "positive-results")

    result.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: query)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)
    XCTAssertTrue(app.navigationBars["Personal"].waitForExistence(timeout: 5))
    for id in ["documents", "photos", "project-plan", "travel-photo", "notes"] {
      XCTAssertTrue(app.buttons["files.item.\(id)"].waitForExistence(timeout: 5), id)
    }
    XCTAssertTrue(app.descendants(matching: .any)["files.list"].exists)
    capture(app, stage: "verified-personal-restored")
    audit(app, stage: "verified-personal-restored")
    try selectTransfers(app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "transfers-remain-empty")
  }

  @MainActor
  func testEmptySearchResultsCloseWithoutChangingFixtureFolder() throws {
    continueAfterFailure = false
    let app = launchSearchFixture()
    defer { app.terminate() }
    let query = openSearch(app)
    query.tap()
    query.typeText("No fixture matches\n")
    waitForSearchSubmission(app, query: query, expected: "No fixture matches")
    XCTAssertTrue(app.staticTexts["No matching ordinary files."].waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["Show in folder"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["search.account.error"].exists)
    capture(app, stage: "empty-results")
    audit(app, stage: "empty-results")
    app.buttons["search.account.close"].tap()
    XCTAssertTrue(app.buttons["files.item.project-plan"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["files.item.travel-photo"].exists)
    XCTAssertTrue(app.navigationBars["Personal"].exists)
  }

  /// CI runs this case separately with the simulator already at AX5 and records
  /// the observed setting. No app font override or audit-category filter is used.
  @MainActor
  func testSearchResultsAtSettledMaximumTextSize() throws {
    continueAfterFailure = false
    let app = launchSearchFixture()
    defer { app.terminate() }
    let query = openSearch(app)
    query.tap()
    query.typeText("No fixture matches\n")
    waitForSearchSubmission(app, query: query, expected: "No fixture matches")
    XCTAssertTrue(app.staticTexts["No matching ordinary files."].waitForExistence(timeout: 10))
    // The single-line query scrolls horizontally. Its body font must retain
    // intrinsic height at AX5 instead of being capped at the default 48 points.
    XCTAssertGreaterThan(query.frame.height, 48, "The query must grow with Dynamic Type.")
    XCTAssertTrue(app.buttons["search.account.close"].isHittable)
    capture(app, stage: "settled-maximum-empty-before-audit")

    // Capture both states before the audit changes Dynamic Type categories.
    // The separate empty-state journey retains its own strict all-category audit.
    try replaceQuery(query, with: "Project plan", in: app)
    waitForSearchSubmission(app, query: query, expected: "Project plan")
    let result = app.buttons.containing(.staticText, identifier: "Project plan.pdf")
      .containing(.staticText, identifier: "Show in folder").firstMatch
    XCTAssertTrue(result.waitForExistence(timeout: 10))
    XCTAssertTrue(result.isHittable)
    let title = result.staticTexts["Project plan.pdf"]
    // The observed default-size title was 20.3 points high. This also rejects
    // accidentally running the dedicated maximum-size case at the default size.
    XCTAssertGreaterThan(title.frame.height, 30)
    for text in ["Project plan.pdf", "Personal", "Show in folder"] {
      XCTAssertTrue(result.staticTexts[text].exists)
    }
    capture(app, stage: "settled-maximum-positive-before-audit")
    audit(app, stage: "settled-maximum-positive")
    app.buttons["search.account.close"].tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: query)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    try selectTransfers(app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
  }

  @MainActor
  private func launchSearchFixture() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light", "--ui-search-results"]
    app.launch()
    return app
  }

  @MainActor
  private func openSearch(_ app: XCUIApplication) -> XCUIElement {
    let action = app.buttons["files.search-account"]
    XCTAssertTrue(action.waitForExistence(timeout: 10))
    action.tap()
    let controls = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ AND (elementType == %d OR elementType == %d)",
        "search.account.query", XCUIElement.ElementType.textField.rawValue,
        XCUIElement.ElementType.textView.rawValue))
    XCTAssertTrue(controls.firstMatch.waitForExistence(timeout: 5))
    XCTAssertEqual(controls.count, 1, "Search must expose one editable query control.")
    XCTAssertEqual(controls.element.elementType, .textField, "Search must use a single-line field.")
    return controls.element
  }

  @MainActor
  private func waitForSearchSubmission(
    _ app: XCUIApplication, query: XCUIElement, expected: String
  ) {
    let keyboardDismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
    XCTAssertEqual(XCTWaiter.wait(for: [keyboardDismissed], timeout: 5), .completed)
    XCTAssertEqual(
      query.value as? String, expected, "Return must submit rather than insert a newline.")
  }

  @MainActor
  private func replaceQuery(_ query: XCUIElement, with value: String, in app: XCUIApplication)
    throws
  {
    enum EditingError: Error { case unavailableOrAmbiguous }
    // A tap can position the caret in the middle of a long single-line query.
    // Replace the native selection instead of deleting a guessed prefix length.
    query.tap()
    query.press(forDuration: 1)
    let actions = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "label == %@ AND (elementType == %d OR elementType == %d)",
        "Select All", XCUIElement.ElementType.button.rawValue,
        XCUIElement.ElementType.menuItem.rawValue))
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        actions.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
      }, object: nil)
    let state = XCTWaiter.wait(for: [ready], timeout: 5)
    let controls = actions.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    guard state == .completed, let selected = controls.last,
      controls.allSatisfy({ $0.frame == selected.frame })
    else {
      capture(app, stage: "maximum-query-selection-unavailable")
      XCTFail("The native Select All action must be available for query replacement.")
      throw EditingError.unavailableOrAmbiguous
    }
    selected.tap()
    capture(app, stage: "maximum-query-selected-all")
    query.typeText(value + "\n")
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
    XCTAssertTrue(app.launchArguments.contains("--ui-testing"))
    XCTAssertTrue(app.launchArguments.contains("--ui-search-results"))
    let provenance = XCTAttachment(
      string: """
        mode=synthetic in-memory HTTPTransport; real SearchClient and SearchHydrator
        required paired flags=--ui-testing --ui-search-results
        launch arguments=\(app.launchArguments.joined(separator: " "))
        stage=\(stage)
        no live server, Keychain, sockets, previews, transfers or mutations
        """)
    provenance.name = "account-search-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "light-account-search-\(stage)-in-memory-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "light-account-search-\(stage)-hierarchy-in-memory-synthetic"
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
          Synthetic in-memory search: \(stage)
          Type: \(issue.auditType)
          Summary: \(issue.compactDescription)
          Details: \(issue.detailedDescription)
          Element identifier: \(element?.identifier ?? "none")
          Element label: \(element?.label ?? "none")
          Element frame: \(String(describing: element?.frame))
          """
        let attachment = XCTAttachment(string: details)
        attachment.name = "account-search-\(stage)-accessibility-issue-synthetic"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        if !capturedIssue {
          capturedIssue = true
          self.capture(app, stage: "\(stage)-accessibility-issue")
        }
        return false
      }
    } catch {
      // Record failure while continuing through hydration and navigation checks.
      // Every issue above remains unaccepted; this catch never changes its result.
      XCTFail("The strict synthetic search accessibility audit failed at \(stage).")
    }
  }
}
