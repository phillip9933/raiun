import UIKit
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
    // A long press can move the caret without opening an editing menu at AX5.
    // Use a fresh Search session to inspect the second verified query's layout.
    app.buttons["search.account.close"].tap()
    let emptyDismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: query)
    XCTAssertEqual(XCTWaiter.wait(for: [emptyDismissed], timeout: 5), .completed)
    let matchingQuery = openSearch(app)
    captureSubmissionState(
      app, query: matchingQuery, stage: "reopened-before-matching-input-assert")
    let shortPrompt =
      UIDevice.current.userInterfaceIdiom == .phone
      && app.launchArguments.contains("--ui-testing")
      && app.launchArguments.contains("--ui-search-results")
      && app.launchArguments.contains("--ui-search-native-field-probe")
      && app.launchArguments.contains("--ui-search-query-short-prompt-comparison")
      && !app.launchArguments.contains("--ui-search-query-fixed-size-comparison")
    let configuredPrompt = shortPrompt ? "Search" : "Search this account"
    XCTAssertEqual(
      matchingQuery.placeholderValue, configuredPrompt,
      "Reopened Search must expose the exact configured prompt.")
    let freshValue = matchingQuery.value as? String
    XCTAssertTrue(
      freshValue == "" || freshValue == configuredPrompt,
      "Reopened Search must have empty input before the matching query is entered.")
    matchingQuery.tap()
    matchingQuery.typeText("Project plan\n")
    waitForSearchSubmission(app, query: matchingQuery, expected: "Project plan")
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
    // Bind the observed native list by its query field before scrolling can
    // recycle that header. Its index stays independent of offscreen children.
    let candidates = app.collectionViews.allElementsBoundByIndex.enumerated().filter {
      $0.element.textFields["search.account.query"].exists
    }
    XCTAssertEqual(candidates.count, 1, "Search must expose one native list containing its query.")
    let listIndex = try XCTUnwrap(candidates.first?.offset)
    let list = app.collectionViews.element(boundBy: listIndex)
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    try revealSearchContent(
      [title, result.staticTexts["Personal"], result.staticTexts["Show in folder"]],
      in: list, app: app, stage: "maximum-result-fully-visible")
    XCTAssertTrue(result.isHittable)
    capture(app, stage: "settled-maximum-positive-before-audit")
    // Restore the editable query before the existing audit so scrolling the
    // result into view cannot conceal its unresolved strict audit finding.
    try revealSearchContent(
      [
        list.staticTexts["Alex Morgan"], list.staticTexts["Server: cloud.example.invalid"],
        matchingQuery,
      ],
      in: list, app: app, towardsTop: true,
      stage: "maximum-query-restored")
    XCTAssertTrue(matchingQuery.isHittable)
    XCTAssertEqual(matchingQuery.value as? String, "Project plan")
    XCTAssertTrue(app.buttons["search.account.close"].isHittable)
    capture(app, stage: "settled-maximum-query-restored-before-audit")
    audit(app, stage: "settled-maximum-positive")
    let close = app.buttons["search.account.close"]
    close.tap()
    let closeDismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: close)
    XCTAssertEqual(XCTWaiter.wait(for: [closeDismissed], timeout: 5), .completed)
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: matchingQuery)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    try selectTransfers(app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
  }

  @MainActor
  private func revealSearchContent(
    _ elements: [XCUIElement], in list: XCUIElement, app: XCUIApplication,
    towardsTop: Bool = false, stage: String
  ) throws {
    enum VisibilityError: Error { case unavailable }
    var navigation: [String] = []
    defer {
      let attachment = XCTAttachment(string: navigation.joined(separator: "\n"))
      attachment.name = "account-search-\(stage)-measured-navigation-synthetic"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    let maximumDrags = 8
    for attempt in 0...maximumDrags {
      let screen = app.frame
      let navigationBar = app.navigationBars["Search"].frame
      let close = app.buttons["search.account.close"].frame
      let listFrame = list.frame.intersection(screen)
      let top = max(listFrame.minY, navigationBar.maxY)
      // The persistent Close panel has the existing 16-point outer padding.
      let bottom = min(listFrame.maxY, close.minY - 16)
      let viewport = CGRect(x: listFrame.minX, y: top, width: listFrame.width, height: bottom - top)
      guard viewport.width > 0, viewport.height > 0 else { break }
      let frames = elements.compactMap { $0.exists ? $0.frame : nil }
      let bounds = frames.reduce(CGRect.null) { $0.union($1) }
      navigation.append("attempt=\(attempt) viewport=\(viewport) frames=\(frames)")
      if frames.count == elements.count,
        frames.allSatisfy({
          $0.width > 0 && $0.height > 0 && viewport.contains($0)
        })
      {
        return
      }
      guard attempt < maximumDrags else { break }
      var reverse = towardsTop
      var distance = min(CGFloat(96), viewport.height / 5)
      if frames.count == elements.count, bounds.height > 0 {
        guard bounds.height <= viewport.height else { break }
        // Center within the spare height so a short overflow correction can
        // also advance the native large-title transition instead of snapping back.
        let cushion = (viewport.height - bounds.height) / 2
        if bounds.minY < viewport.minY {
          reverse = true
          distance = min(distance, viewport.minY - bounds.minY + cushion)
        } else if bounds.maxY > viewport.maxY {
          reverse = false
          distance = min(distance, bounds.maxY - viewport.maxY + cushion)
        }
      }
      let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
        CGVector(dx: viewport.midX - screen.minX, dy: viewport.midY - screen.minY))
      let end = start.withOffset(CGVector(dx: 0, dy: reverse ? distance : -distance))
      start.press(
        forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: stage + "-visibility-failed")
    XCTFail("Search content must be fully visible between navigation and Close: " + stage)
    throw VisibilityError.unavailable
  }

  @MainActor
  private func launchSearchFixture() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light", "--ui-search-results"]
    let geometryMode =
      ProcessInfo.processInfo.environment["IOS_SEARCH_GEOMETRY_MODE"] ?? "uninstrumented"
    XCTAssertTrue(
      geometryMode == "observe" || geometryMode == "uninstrumented"
        || geometryMode == "native-field" || geometryMode == "fixed-size-comparison"
        || geometryMode == "short-prompt-comparison",
      "Search mode must be observe, uninstrumented, native-field, fixed-size-comparison or short-prompt-comparison."
    )
    if geometryMode == "observe" { app.launchArguments.append("--ui-search-geometry-probe") }
    if geometryMode == "native-field" || geometryMode == "fixed-size-comparison"
      || geometryMode == "short-prompt-comparison"
    {
      app.launchArguments.append("--ui-search-native-field-probe")
    }
    if geometryMode == "fixed-size-comparison" {
      app.launchArguments.append("--ui-search-query-fixed-size-comparison")
    }
    if geometryMode == "short-prompt-comparison" {
      app.launchArguments.append("--ui-search-query-short-prompt-comparison")
    }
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
    let stage = expected == "Project plan" ? "matching" : "empty"
    captureSubmissionState(app, query: query, stage: stage + "-after-type")
    let result = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
    if !result {
      captureSubmissionState(
        app, query: query, stage: stage + "-keyboard-wait-failed", waitResult: result)
    }
    XCTAssertTrue(result)
    XCTAssertEqual(
      query.value as? String, expected, "Return must submit rather than insert a newline.")
  }

  @MainActor
  private func captureSubmissionState(
    _ app: XCUIApplication, query: XCUIElement, stage: String,
    waitResult: Bool? = nil
  ) {
    XCTAssertTrue(app.launchArguments.contains("--ui-testing"))
    XCTAssertTrue(app.launchArguments.contains("--ui-search-results"))
    let started = ProcessInfo.processInfo.systemUptime
    let value = query.value as? String
    let queryFrame = query.frame
    let keyboardFrames = app.keyboards.allElementsBoundByIndex.map { $0.frame }
    let stateObserved = ProcessInfo.processInfo.systemUptime
    capture(app, stage: stage)
    let finished = ProcessInfo.processInfo.systemUptime
    let state = XCTAttachment(
      string: """
        mode=paired synthetic Search fixture; sequential observations, not an atomic snapshot
        stage=\(stage) waitResult=\(String(describing: waitResult))
        stateObservationUptime=\(started)...\(stateObserved)
        screenshotAndAXUptime=\(stateObserved)...\(finished)
        queryValue=\(String(describing: value)) queryFrame=\(queryFrame)
        keyboardCount=\(keyboardFrames.count) keyboardFrames=\(keyboardFrames)
        """)
    state.name = "account-search-\(stage)-input-state-synthetic"
    state.lifetime = .keepAlways
    add(state)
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
