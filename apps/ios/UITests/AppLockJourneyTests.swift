import XCTest

/// Actual root/scene/touch journeys with private settings and controlled Debug authentication.
/// These are not real LA prompts, physical protection or app-switcher snapshot acceptance.
final class AppLockJourneyTests: XCTestCase {
  private static let sampleFileIDs = [
    "documents", "photos", "project-plan", "travel-photo", "notes",
  ].map { "files.item.\($0)" }

  @MainActor
  func testColdEnabledLaunchKeepsSampleContentClosed() throws {
    let app = launch("enabled-success")
    defer { app.terminate() }
    requireLocked(app, stage: "cold-locked")
    audit(app, stage: "cold-locked")
    requireNoSampleContent(app)
  }

  @MainActor
  func testExplicitUnlockReachesSampleFiles() throws {
    let app = launch("enabled-success")
    defer { app.terminate() }
    requireLocked(app, stage: "unlock-locked")
    app.buttons["app-lock.unlock"].tap()
    requireFiles(app, stage: "unlock-ready")
    audit(app, stage: "unlock-ready")
  }

  @MainActor
  func testCancelledUnlockRequiresManualRetry() throws {
    let app = launch("enabled-cancel-then-success")
    defer { app.terminate() }
    requireLocked(app, stage: "cancel-locked")
    app.buttons["app-lock.unlock"].tap()
    requireLocked(app, stage: "cancelled-locked")
    XCTAssertFalse(app.staticTexts["app-lock.authentication-error"].exists)
    audit(app, stage: "cancelled-locked")
    // An explicit second touch is the user journey, not an automatic input retry.
    requireNoSampleContent(app)
    XCTAssertTrue(app.buttons["app-lock.unlock"].isHittable)
    app.buttons["app-lock.unlock"].tap()
    requireFiles(app, stage: "retry-ready")
  }

  @MainActor
  func testBackgroundFromDetailsRequiresFreshUnlockWithoutRevivingModal() throws {
    let app = launch(
      "enabled-success",
      coverObservation: ProcessInfo.processInfo.environment["IOS_APP_LOCK_OBSERVE_COVER"])
    defer { app.terminate() }
    requireLocked(app, stage: "details-initial-locked")
    app.buttons["app-lock.unlock"].tap()
    requireFiles(app, stage: "details-ready")
    let file = app.buttons["files.item.project-plan"]
    XCTAssertTrue(file.isHittable)
    let actions = app.buttons["files.actions.project-plan"]
    XCTAssertTrue(actions.exists)
    XCTAssertTrue(actions.isEnabled)
    XCTAssertTrue(actions.isHittable)
    let actionFrame = actions.frame
    XCTAssertTrue(
      [actionFrame.minX, actionFrame.minY, actionFrame.width, actionFrame.height].allSatisfy {
        $0.isFinite
      })
    XCTAssertGreaterThanOrEqual(actionFrame.width, 44)
    XCTAssertGreaterThanOrEqual(actionFrame.height, 44)
    XCTAssertTrue(app.frame.contains(actionFrame))
    actions.tap()
    let details = app.buttons["Details"]
    XCTAssertTrue(details.waitForExistence(timeout: 5))
    XCTAssertTrue(details.isHittable)
    details.tap()
    let bar = app.navigationBars["Details"]
    let appeared = bar.waitForExistence(timeout: 5)
    capture(app, stage: "details-open")
    XCTAssertTrue(appeared)
    XCTAssertTrue(bar.buttons["Done"].isHittable)
    XCTAssertTrue(app.staticTexts["Name"].exists)
    XCTAssertGreaterThan(app.staticTexts.matching(identifier: "Project plan.pdf").count, 0)
    backgroundAndReturn(app)
    requireLocked(app, stage: "details-locked-return")
    XCTAssertFalse(bar.exists)
    audit(app, stage: "details-locked-return")
    app.buttons["app-lock.unlock"].tap()
    requireFiles(app, stage: "details-ready-return")
    XCTAssertFalse(app.navigationBars["Details"].exists)
    XCTAssertFalse(app.buttons["Done"].exists)
  }

  @MainActor
  func testDisabledLaunchAndBackgroundPreserveSampleFiles() throws {
    let app = launch("disabled")
    defer { app.terminate() }
    requireFiles(app, stage: "disabled-ready")
    let original = app.buttons["files.item.project-plan"].label
    backgroundAndReturn(app)
    requireFiles(app, stage: "disabled-return")
    XCTAssertEqual(app.buttons["files.item.project-plan"].label, original)
    audit(app, stage: "disabled-return")
  }

  @MainActor
  func testViewAndHistoryWithAppLockDisabled() throws {
    try requireMenuControlSelection()
    let app = launch("disabled")
    defer { app.terminate() }
    try requireViewAndHistory(app, stage: "menu-disabled")
  }

  @MainActor
  func testViewAndHistoryAfterUnlockWithCoverObservation() throws {
    try requireMenuControlSelection()
    let app = launch("enabled-success", coverObservation: "1")
    defer { app.terminate() }
    requireLocked(app, stage: "menu-enabled-cold")
    app.buttons["app-lock.unlock"].tap()
    try requireViewAndHistory(app, stage: "menu-enabled")
  }

  private func requireMenuControlSelection() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["IOS_APP_LOCK_MENU_CONTROL"] == "1",
      "The synthetic menu pair is only run by the selected diagnostic.")
  }

  @MainActor
  private func requireViewAndHistory(_ app: XCUIApplication, stage: String) throws {
    requireFiles(app, stage: stage + "-files")
    app.buttons["files.item.documents"].tap()
    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Documents", in: app, timeout: 5))
    capture(app, stage: stage + "-before-tap")
    try FilesToolbarNavigation.openViewAndHistory(in: app)
    let gridView = app.buttons["files.view-toggle"]
    let menuPresented = gridView.waitForExistence(timeout: 5)
    capture(app, stage: stage + "-after-tap")
    XCTAssertFalse(app.staticTexts["app-lock.heading"].exists)
    XCTAssertTrue(menuPresented)
    XCTAssertTrue(gridView.isHittable)
  }

  @MainActor
  private func launch(_ mode: String, coverObservation: String? = nil) -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-app-lock", mode, "--ui-theme", "light"]
    guard coverObservation == nil || coverObservation == "0" || coverObservation == "1" else {
      XCTFail("Invalid synthetic cover observation option")
      return app
    }
    if coverObservation == "1" { app.launchArguments.append("--ui-observe-app-lock-cover") }
    app.launch()
    return app
  }

  @MainActor
  private func requireLocked(_ app: XCUIApplication, stage: String) {
    let unlock = app.buttons["app-lock.unlock"]
    let ready = unlock.waitForExistence(timeout: 10)
    capture(app, stage: stage)
    XCTAssertTrue(ready)
    XCTAssertTrue(unlock.isEnabled)
    XCTAssertTrue(unlock.isHittable)
    XCTAssertGreaterThanOrEqual(unlock.frame.width, 44)
    XCTAssertGreaterThanOrEqual(unlock.frame.height, 44)
    XCTAssertTrue(app.frame.contains(unlock.frame))
    XCTAssertEqual(app.staticTexts["app-lock.heading"].label, "Raiun is locked")
    XCTAssertFalse(app.buttons["app-lock.reconcile"].exists)
    XCTAssertFalse(app.buttons["app-lock.retry"].exists)
    requireNoSampleContent(app)
  }

  @MainActor
  private func requireNoSampleContent(_ app: XCUIApplication) {
    XCTAssertEqual(sampleFiles(in: app).count, 0)
    XCTAssertFalse(app.staticTexts["Alex Morgan"].exists)
    XCTAssertEqual(app.staticTexts.matching(identifier: "Project plan.pdf").count, 0)
    XCTAssertFalse(app.navigationBars["Details"].exists)
    XCTAssertFalse(app.textFields["files.search"].exists)
    XCTAssertFalse(app.buttons["files.search.toggle"].exists)
  }

  @MainActor
  private func requireFiles(_ app: XCUIApplication, stage: String) {
    let file = app.buttons["files.item.project-plan"]
    let ready = file.waitForExistence(timeout: 10)
    capture(app, stage: stage)
    let personal = FilesBrowserChrome.isAt("Personal", in: app)
    let locked = app.staticTexts["app-lock.heading"].exists
    let canUnlock = app.buttons["app-lock.unlock"].exists
    let canReconcile = app.buttons["app-lock.reconcile"].exists
    XCTAssertTrue(ready)
    XCTAssertTrue(personal)
    let discovered = sampleFiles(in: app).allElementsBoundByAccessibilityElement.map(\.identifier)
    XCTAssertEqual(Set(discovered), Set(Self.sampleFileIDs))
    XCTAssertFalse(locked)
    XCTAssertFalse(canUnlock)
    XCTAssertFalse(canReconcile)
    guard ready, personal, !locked, !canUnlock, !canReconcile else { return }
    let reachable = FilesReachability.reveal(file, in: app.collectionViews["files.list"], app: app)
    if !reachable { capture(app, stage: "\(stage)-file-unreachable") }
    XCTAssertTrue(reachable)
    XCTAssertTrue(file.isHittable)
  }

  @MainActor
  private func sampleFiles(in app: XCUIApplication) -> XCUIElementQuery {
    app.buttons.matching(NSPredicate(format: "identifier IN %@", Self.sampleFileIDs))
  }

  @MainActor
  private func backgroundAndReturn(_ app: XCUIApplication) {
    XCUIDevice.shared.press(.home)
    let before = app.state
    let background =
      before == .runningBackground || before == .runningBackgroundSuspended
      || app.wait(for: .runningBackground, timeout: 5)
    XCTAssertTrue(background || app.state == .runningBackgroundSuspended)
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "app-lock-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "app-lock-\(stage)-hierarchy-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
    let provenance = XCTAttachment(
      string: """
        Paired IOS-017 app-lock UI fixture; private canonical settings and actual root/scene.
        Controlled Debug authentication; no native LA prompt, live server or physical acceptance.
        Stage: \(stage)
        """)
    provenance.name = "app-lock-\(stage)-provenance-synthetic"
    provenance.lifetime = .keepAlways
    add(provenance)
  }

  @MainActor
  private func audit(_ app: XCUIApplication, stage: String) {
    let previous = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previous }
    var captured = false
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        var element = "none"
        if let target = issue.element {
          do {
            let snapshot = try target.snapshot()
            element =
              "identifier=\(snapshot.identifier) label=\(snapshot.label) frame=\(snapshot.frame)"
          } catch {
            element = "native snapshot failed (\(String(reflecting: type(of: error))))"
          }
        }
        let details = XCTAttachment(
          string: """
            App-lock synthetic stage: \(stage)
            Type: \(issue.auditType)
            Summary: \(issue.compactDescription)
            Details: \(issue.detailedDescription)
            Element: \(element)
            """)
        details.name = "app-lock-\(stage)-accessibility-issue-synthetic"
        details.lifetime = .keepAlways
        self.add(details)
        if !captured {
          captured = true
          self.capture(app, stage: "\(stage)-accessibility-issue")
        }
        return false
      }
    } catch {
      XCTFail("The strict app-lock accessibility audit failed.")
    }
  }
}
