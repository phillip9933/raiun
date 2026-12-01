import CoreGraphics
import XCTest

/// Real native presentation and clients/parsers over the IOS-012 memory actor.
/// These journeys do not establish live-server sharing or clipboard delivery.
final class PublicLinksJourneyTests: XCTestCase {
  @MainActor
  func testPublicLinkFixtureCannotAuthorizeInternalRecipientSearchOrCreate() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    let entry = app.buttons["sharing.internal-create"]
    reveal(entry, in: app)
    entry.tap()
    let query = app.textFields["internal-share-create.query"]
    XCTAssertTrue(query.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["internal-share-create.submit"].isEnabled)
    revealRecipientQuery(query, in: app)
    XCTAssertTrue(query.isEnabled)
    capture(app, stage: "internal-recipient-query-before-tap")
    query.tap()
    capture(app, stage: "internal-recipient-query-after-tap")
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    query.typeText("Alex\n")
    waitAbsent(app.keyboards.firstMatch)
    let notice = app.staticTexts["internal-share-create.notice"]
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertTrue(notice.label.contains("Sharing needs a connected server"))
    XCTAssertFalse(app.buttons["internal-share-create.submit"].isEnabled)
    XCTAssertFalse(app.buttons["internal-share-create.recipient"].exists)
    capture(app, stage: "internal-recipient-search-sample-refusal")
    audit(app, stage: "internal-recipient-search-sample-refusal")
    app.buttons["internal-share-create.cancel"].tap()
    waitAbsent(app.buttons["internal-share-create.cancel"])
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
    try closeSharingAndCheckFiles(
      app, original: original, stage: "internal-refusal-transfers-empty")
  }

  @MainActor
  func testDarkSharingAccessibilityPreservesFilesAndTransfers() throws {
    continueAfterFailure = false
    let app = launchFixture(theme: "dark")
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    capture(app, stage: "initial-sharing")
    audit(app, stage: "initial-sharing")
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
    try closeSharingAndCheckFiles(app, original: original, stage: "initial-sharing-transfers-empty")
  }

  @MainActor
  func testDarkProtectedFormAccessibilityAndCancelPreserveShares() throws {
    continueAfterFailure = false
    let app = launchFixture(theme: "dark")
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    openCreate(app)
    XCTAssertFalse(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "empty-create-form")
    audit(app, stage: "empty-create-form")
    app.buttons["public-link-create.cancel"].tap()
    waitAbsent(app.buttons["public-link-create.cancel"])
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.staticTexts["Review copy"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
    try closeSharingAndCheckFiles(app, original: original, stage: "form-cancel-transfers-empty")
  }

  @MainActor
  func testInitialSharingAccessibilityPreservesFilesAndTransfers() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    capture(app, stage: "initial-sharing")
    audit(app, stage: "initial-sharing")
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
    try closeSharingAndCheckFiles(app, original: original, stage: "initial-sharing-transfers-empty")
  }

  @MainActor
  func testProtectedFormAccessibilityAndCancelPreserveShares() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    openCreate(app)
    XCTAssertFalse(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "empty-create-form")
    audit(app, stage: "empty-create-form")
    app.buttons["public-link-create.cancel"].tap()
    waitAbsent(app.buttons["public-link-create.cancel"])
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.staticTexts["Review copy"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
    try closeSharingAndCheckFiles(app, original: original, stage: "form-cancel-transfers-empty")
  }

  @MainActor
  func testCreateFormEditsCancelWithoutCreatingLinkOrChangingFiles() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    openCreate(app)
    XCTAssertFalse(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "empty-create-form")
    fillForm(app, label: "Discarded draft", password: "Do not create")
    XCTAssertTrue(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "edited-create-form-before-cancel")
    // Inspect the native password options without guessing a system menu label
    // or changing password services. The original cancel assertions stay active.
    let secret = app.secureTextFields["public-link-create.password"]
    reveal(secret, in: app)
    secret.tap()
    capture(app, stage: "edited-password-native-options")
    app.navigationBars["Create public link"].tap()
    capture(app, stage: "edited-password-native-options-dismissed")
    app.buttons["public-link-create.cancel"].tap()
    waitAbsent(app.buttons["public-link-create.cancel"])
    XCTAssertTrue(app.navigationBars["Sharing"].exists)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.staticTexts["Discarded draft"].exists)
    XCTAssertFalse(app.staticTexts["Review copy"].exists)
    XCTAssertFalse(app.buttons["Refresh sharing"].exists)
    openCreate(app)
    let name = app.textFields["public-link-create.label"]
    reveal(name, in: app)
    XCTAssertEqual(name.label, "Link name, optional")
    XCTAssertEqual(name.value as? String, "Optional")
    XCTAssertTrue(app.staticTexts["Link name"].exists)
    XCTAssertTrue(app.staticTexts["Password"].exists)
    XCTAssertFalse(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "reopened-empty-form")
    app.buttons["public-link-create.cancel"].tap()
    waitAbsent(app.buttons["public-link-create.cancel"])
    app.buttons["sharing.close"].tap()
    waitAbsent(app.buttons["sharing.close"])
    XCTAssertEqual(fileLabels(app), original)
    // Re-inspection uses the same process actor, rather than resetting state
    // when Sharing closes. A mistakenly accepted create remains observable.
    openSharing(app)
    XCTAssertFalse(app.staticTexts["Review copy"].exists)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertEqual(app.buttons.matching(identifier: "Copy link").count, 0)
    capture(app, stage: "sharing-unchanged-after-cancel")
    app.buttons["sharing.close"].tap()
    waitAbsent(app.buttons["sharing.close"])
    try selectTransfers(app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "cancel-transfers-empty")
  }

  @MainActor
  func testProtectedCreateAndCopyPreserveUnrelatedShare() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    createLink(app, capturePasswordInput: false)
    capture(app, stage: "created-and-refreshed")

    let copy = app.buttons["Copy link"]
    reveal(copy, in: app)
    XCTAssertEqual(app.buttons.matching(identifier: "Copy link").count, 1)
    copy.tap()
    let copyStatus = app.staticTexts["sharing.link-copy-status"]
    waitForStatus(
      app, prefix: "Link copied on this device.", identifier: "sharing.link-copy-status")
    XCTAssertTrue(copyStatus.isHittable)
    XCTAssertGreaterThanOrEqual(copyStatus.frame.minY, app.navigationBars["Sharing"].frame.maxY)
    XCTAssertLessThanOrEqual(copyStatus.frame.maxY, app.buttons["sharing.close"].frame.minY)
    XCTAssertFalse(app.staticTexts["sharing.link-status"].exists)
    reveal(app.staticTexts["Review copy"], in: app)
    XCTAssertTrue(app.staticTexts["Review copy"].exists)
    capture(app, stage: "explicit-copy-acknowledged")
    try closeSharingAndCheckFiles(app, original: original, stage: "create-copy-transfers-empty")
  }

  @MainActor
  func testCreatedProtectedLinkAccessibilityPreservesUnrelatedShareFilesAndTransfers() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    createLink(app)
    capture(app, stage: "created-and-refreshed")
    audit(app, stage: "created-and-refreshed")
    try closeSharingAndCheckFiles(app, original: original, stage: "created-audit-transfers-empty")
  }

  @MainActor
  func testConfirmedRevokePreservesUnrelatedShare() throws {
    continueAfterFailure = false
    let app = launchFixture()
    defer { app.terminate() }
    let original = fileLabels(app)
    openSharing(app)
    createLink(app)
    let revoke = app.buttons["Revoke link"]
    reveal(revoke, in: app)
    revoke.tap()
    let dismiss = revokeDismissControl(app)
    capture(app, stage: "revoke-confirmation-before-cancel")
    dismiss.tap()
    waitAbsent(dismiss)
    XCTAssertTrue(app.staticTexts["Review copy"].exists)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    reveal(revoke, in: app)
    revoke.tap()
    _ = revokeDismissControl(app)
    let confirmations = app.buttons.matching(identifier: "Revoke link")
      .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    let confirm = try XCTUnwrap(confirmations.last)
    capture(app, stage: "revoke-confirmation-before-confirm")
    confirm.tap()
    waitForStatus(app, prefix: "Link revoked.")
    XCTAssertFalse(app.staticTexts["Review copy"].exists)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
    XCTAssertFalse(app.buttons["Revoke link"].exists)
    capture(app, stage: "revoked-unrelated-share-preserved")
    audit(app, stage: "revoked-unrelated-share-preserved")
    try closeSharingAndCheckFiles(app, original: original, stage: "revoke-transfers-empty")
  }

  @MainActor
  private func revokeDismissControl(_ app: XCUIApplication) -> XCUIElement {
    let cancel = app.buttons["Cancel"]
    let popoverDismiss = app.otherElements["PopoverDismissRegion"]
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        (cancel.exists && cancel.isHittable) || (popoverDismiss.exists && popoverDismiss.isHittable)
      }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
    // Native popover confirmations dismiss outside instead of displaying Cancel.
    return cancel.exists && cancel.isHittable ? cancel : popoverDismiss
  }

  @MainActor
  private func closeSharingAndCheckFiles(
    _ app: XCUIApplication, original: [String], stage: String
  ) throws {
    app.buttons["sharing.close"].tap()
    waitAbsent(app.buttons["sharing.close"])
    XCTAssertEqual(fileLabels(app), original)
    XCTAssertTrue(app.navigationBars["Personal"].exists)
    try selectTransfers(app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: stage)
  }

  @MainActor
  private func createLink(_ app: XCUIApplication, capturePasswordInput: Bool = true) {
    openCreate(app)
    fillForm(
      app, label: "Review copy", password: "Native fixture password!",
      capturePasswordInput: capturePasswordInput)
    capture(app, stage: "protected-create-ready")
    let submit = app.buttons["public-link-create.submit"]
    XCTAssertTrue(submit.isEnabled)
    XCTAssertTrue(submit.isHittable)
    submit.tap()
    waitAbsent(submit)
    waitForStatus(app, prefix: "Link created.")
    capture(app, stage: "creation-acknowledged-before-revealing-shares")
    // A native List can discard offscreen accessibility rows after refresh.
    // Navigate to both records before asserting their contents.
    revealCreatedShare(app.staticTexts["Review copy"], in: app)
    XCTAssertTrue(app.staticTexts["Review copy"].exists)
    reveal(app.staticTexts["Existing team link"], in: app)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Refresh sharing"].exists)
  }

  @MainActor
  private func launchFixture(theme: String = "light") -> XCUIApplication {
    precondition(theme == "light" || theme == "dark")
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", theme, "--ui-public-links"]
    app.launch()
    XCTAssertTrue(app.buttons["files.item.project-plan"].waitForExistence(timeout: 10))
    return app
  }

  @MainActor
  private func fileLabels(_ app: XCUIApplication) -> [String] {
    ["documents", "photos", "project-plan", "travel-photo", "notes"].map {
      let item = app.buttons["files.item.\($0)"]
      XCTAssertTrue(item.exists || item.waitForExistence(timeout: 5))
      return item.label
    }
  }

  @MainActor
  private func openSharing(_ app: XCUIApplication) {
    let item = app.buttons["files.item.project-plan"]
    reveal(item, in: app)
    item.press(forDuration: 1)
    let entry = app.buttons["Sharing"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    entry.tap()
    XCTAssertTrue(app.navigationBars["Sharing"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Existing team link"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.descendants(matching: .any)["sharing.error"].exists)
  }

  @MainActor
  private func openCreate(_ app: XCUIApplication) {
    let create = app.buttons["Create protected link"]
    reveal(create, in: app)
    XCTAssertTrue(create.isEnabled)
    create.tap()
    XCTAssertTrue(app.navigationBars["Create public link"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["public-link-create.cancel"].isHittable)
    XCTAssertTrue(app.buttons["public-link-create.submit"].isHittable)
  }

  @MainActor
  private func fillForm(
    _ app: XCUIApplication, label: String, password: String, capturePasswordInput: Bool = true
  ) {
    let name = app.textFields["public-link-create.label"]
    reveal(name, in: app)
    name.tap()
    name.typeText(label + "\n")
    let secret = app.secureTextFields["public-link-create.password"]
    XCTAssertTrue(secret.waitForExistence(timeout: 5))
    reveal(secret, in: app)
    // Name's Return moves focus to the real native secure field.
    capture(app, stage: "password-focused-before-typing", includeVisuals: capturePasswordInput)
    secret.typeText(password)
    capture(app, stage: "password-typed-before-return", includeVisuals: capturePasswordInput)
    secret.typeText("\n")
    waitAbsent(app.keyboards.firstMatch)
  }

  @MainActor
  private func waitForStatus(
    _ app: XCUIApplication, prefix: String, identifier: String = "sharing.link-status"
  ) {
    let status = app.staticTexts[identifier]
    let expected = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND label BEGINSWITH %@", prefix),
      object: status)
    let result = XCTWaiter.wait(for: [expected], timeout: 10)
    if result != .completed { capture(app, stage: "status-wait-failed") }
    XCTAssertEqual(result, .completed)
  }

  @MainActor
  private func waitAbsent(_ element: XCUIElement) {
    let absent = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: element)
    XCTAssertEqual(XCTWaiter.wait(for: [absent], timeout: 5), .completed)
  }

  @MainActor
  private func revealCreatedShare(_ element: XCUIElement, in app: XCUIApplication) {
    // The refreshed created row is below the status/header when recycled out of AX.
    // Use a present target's frame to reverse direction if it is above the viewport.
    if element.exists && element.isHittable { return }
    let top = max(app.frame.minY, app.navigationBars["Sharing"].frame.maxY)
    let target = element.exists ? element.frame : .null
    let hasUsableFrame =
      !target.isNull && !target.isEmpty
      && [target.minX, target.minY, target.maxX, target.maxY].allSatisfy { $0.isFinite }
    let startsAbove = hasUsableFrame && target.minY < top
    for downward in [startsAbove, !startsAbove] {
      for _ in 0..<(downward ? 6 : 8) {
        if element.exists && element.isHittable { return }
        if downward {
          app.swipeDown()
        } else {
          app.swipeUp()
        }
      }
    }
    XCTAssertTrue(element.exists && element.isHittable, "Expected a visible native control.")
  }

  @MainActor
  private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
    // Native lists may recycle rows and the strict audit may leave a different
    // scroll position. Navigate in both directions; never repeat an action.
    for _ in 0..<6 {
      if element.exists && element.isHittable { return }
      app.swipeDown()
    }
    for _ in 0..<8 {
      if element.exists && element.isHittable { return }
      app.swipeUp()
    }
    XCTAssertTrue(element.exists && element.isHittable, "Expected a visible native control.")
  }

  @MainActor
  private func revealRecipientQuery(_ query: XCUIElement, in app: XCUIApplication) {
    let navigation = app.navigationBars["Share with people"]
    let actions = app.buttons["internal-share-create.submit"]
    // Hittable can include a partly covered field. Use the measured interval
    // between navigation and persistent actions, with one input-height clearance.
    for _ in 0..<8 {
      guard query.exists, navigation.exists, actions.exists else { break }
      let frame = query.frame
      let top = max(app.frame.minY, navigation.frame.maxY)
      let bottom = min(app.frame.maxY, actions.frame.minY)
      let minimum = top + frame.height
      let maximum = bottom - frame.height
      guard frame.height > 0, maximum - minimum >= frame.height else { break }
      if frame.minY >= minimum && frame.maxY <= maximum && query.isHittable { return }
      let displacement: CGFloat
      if frame.minY < minimum {
        displacement = minimum - frame.minY
      } else if frame.maxY > maximum {
        displacement = maximum - frame.maxY
      } else {
        break
      }
      let distance = min(abs(displacement), (bottom - top) / 4)
      let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
        CGVector(dx: app.frame.midX - app.frame.minX, dy: (top + bottom) / 2 - app.frame.minY))
      let end = start.withOffset(CGVector(dx: 0, dy: displacement > 0 ? distance : -distance))
      start.press(
        forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: "internal-recipient-query-obscured")
    XCTFail("The recipient search field must be visible between navigation and persistent actions.")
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
  private func capture(_ app: XCUIApplication, stage: String, includeVisuals: Bool = true) {
    let theme = app.launchArguments.contains("dark") ? "dark" : "light"
    XCTAssertEqual(app.launchArguments, ["--ui-testing", "--ui-theme", theme, "--ui-public-links"])
    let provenance = XCTAttachment(
      string: """
        IOS-012; paired flags=--ui-testing --ui-public-links; theme=\(theme); stage=\(stage)
        fixed in-memory actor; real ItemSharingClient/PublicLinksClient and protocol parsers
        native SwiftUI/UIKit presentation; synthetic password and transient URL only
        no live account, sockets, Keychain, persisted shares or server acceptance
        Copy tests explicit native action/acknowledgement, not cross-app clipboard delivery
        """)
    provenance.name = "public-links-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    guard includeVisuals else { return }
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "\(theme)-public-links-\(stage)-in-memory-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "\(theme)-public-links-\(stage)-hierarchy-in-memory-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  private func audit(_ app: XCUIApplication, stage: String) {
    let previous = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previous }
    var capturedIssue = false
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        var identifier = "none"
        var label = "none"
        var frame = "nil"
        var snapshotStatus = "no issue element"
        if let element = issue.element {
          do {
            // Native attribute reads otherwise resolve the same live query three times.
            let snapshot = try element.snapshot()
            identifier = snapshot.identifier
            label = snapshot.label
            frame = String(describing: snapshot.frame)
            snapshotStatus = "captured"
          } catch {
            identifier = "unavailable"
            label = "unavailable"
            frame = "unavailable"
            snapshotStatus = "failed (\(String(reflecting: type(of: error))))"
          }
        }
        let details = XCTAttachment(
          string: """
            Synthetic public links: \(stage)
            Type: \(issue.auditType)
            Summary: \(issue.compactDescription)
            Details: \(issue.detailedDescription)
            Element: \(identifier)
            Label: \(label)
            Frame: \(frame)
            Snapshot: \(snapshotStatus)
            """)
        details.name = "public-links-\(stage)-accessibility-issue-synthetic"
        details.lifetime = .keepAlways
        self.add(details)
        if !capturedIssue {
          capturedIssue = true
          self.capture(app, stage: "\(stage)-accessibility-issue")
        }
        return false
      }
    } catch {
      XCTFail("The strict synthetic public-link accessibility audit failed at \(stage).")
    }
  }
}
