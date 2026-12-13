import CoreGraphics
import XCTest

/// Adds scrolled Settings coverage without replacing the original top audit.
/// CI selects the accessibility variant only after changing and observing the
/// Simulator system category; expected labels below are not observed categories.
final class SettingsJourneyTests: XCTestCase {
  @MainActor
  func testScrolledAboutAtDefaultTextSize() throws {
    try auditScrolledAbout(expectedSystemSize: "large")
  }

  // Each large-text group has its own native case and unchanged 120-second limit.
  @MainActor
  func testScrolledAboutUpperAtAccessibilityTextSize() throws {
    try auditScrolledAbout(expectedSystemSize: "accessibility-extra-large", onlyGroup: .upper)
  }

  @MainActor
  func testScrolledAboutLowerAtAccessibilityTextSize() throws {
    try auditScrolledAbout(expectedSystemSize: "accessibility-extra-large", onlyGroup: .lower)
  }

  private enum AboutGroup: String {
    case upper = "about-upper"
    case lower = "about-lower"
  }

  @MainActor
  private func auditScrolledAbout(expectedSystemSize: String, onlyGroup: AboutGroup? = nil) throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light"]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)
    let form = app.collectionViews["screen.settings"]
    XCTAssertTrue(form.waitForExistence(timeout: 10))
    let anchors = [
      // iOS 18 renders Form section headers in uppercase; iOS 26 uses title
      // case. Both identify the same actual header, with identical visibility checks.
      app.staticTexts.matching(
        NSPredicate(format: "label == %@ OR label == %@", "About", "ABOUT")
      ).firstMatch,
      app.staticTexts.matching(
        NSPredicate(
          format: "label == %@ OR label == %@", "App, Raiun for iOS", "Raiun for iOS")
      ).firstMatch,
      app.staticTexts["An independent OpenCloud client."],
      nativeLink("Source and support", in: app),
      app.staticTexts["Licensed under AGPL-3.0-only."],
    ]
    capture(app, anchors: anchors, expectedSize: expectedSystemSize, stage: "top-before-scroll")
    let groups = [
      (AboutGroup.upper, Array(anchors.prefix(3))),
      (AboutGroup.lower, Array(anchors.dropFirst(3))),
    ]
    for (selectedGroup, group) in groups where onlyGroup == nil || onlyGroup == selectedGroup {
      let stage = selectedGroup.rawValue
      revealAbout(app, form: form, anchors: group, expectedSize: expectedSystemSize, stage: stage)
      capture(app, anchors: group, expectedSize: expectedSystemSize, stage: stage + "-before-audit")
      audit(app, expectedSize: expectedSystemSize, stage: stage)
      capture(app, anchors: group, expectedSize: expectedSystemSize, stage: stage + "-after-audit")
    }
  }

  @MainActor
  func testAppearanceLanguageAtDefaultTextSize() throws {
    try auditAppearanceLanguage(expectedSystemSize: "large")
  }

  @MainActor
  func testAppearanceBackDoesNotShowOpeningRaiun() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-lock-window-diagnostics"]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)

    let appearanceLink = app.buttons["settings.appearance-link"]
    XCTAssertTrue(appearanceLink.waitForExistence(timeout: 5))
    XCTAssertTrue(appearanceLink.isHittable)
    let before = try XCTUnwrap(
      (appearanceLink.value as? String).flatMap { UInt($0) },
      "Expected the window cover transition count before opening Appearance.")
    appearanceLink.tap()

    let appearanceBar = app.navigationBars["Appearance"]
    XCTAssertTrue(appearanceBar.waitForExistence(timeout: 5))
    XCTAssertTrue(app.collectionViews["screen.appearance"].waitForExistence(timeout: 5))
    let backToSettings = appearanceBar.buttons["Settings"]
    XCTAssertTrue(backToSettings.isHittable)
    backToSettings.tap()

    XCTAssertFalse(app.staticTexts["Opening Raiun"].exists)
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    XCTAssertTrue(appearanceLink.isHittable)
    // The count also detects a cover that appeared and disappeared during the transition.
    let after = try XCTUnwrap(
      (appearanceLink.value as? String).flatMap { UInt($0) },
      "Expected the window cover transition count after returning to Settings.")
    XCTAssertEqual(after, before, "A window cover appeared during the Appearance round trip.")
  }

  @MainActor
  func testClosingEncryptedSpacesRestoresSettingsWithoutStartupCover() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "dark", "--ui-lock-window-diagnostics",
      "--ui-vault-settings-return",
    ]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)
    let entry = app.buttons["settings.encrypted-spaces"]
    let appearance = app.buttons["settings.appearance-link"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    let before = try XCTUnwrap((appearance.value as? String).flatMap { UInt($0) })
    entry.tap()
    let close = app.buttons["vault.browser.close"]
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Vault closed"].exists)
    XCTAssertFalse(appearance.exists)
    close.tap()
    XCTAssertTrue(appearance.waitForExistence(timeout: 5))
    XCTAssertTrue(appearance.isHittable)
    XCTAssertFalse(app.staticTexts["Opening Raiun"].exists)
    XCTAssertFalse(close.exists)
    let after = try XCTUnwrap((appearance.value as? String).flatMap { UInt($0) })
    XCTAssertEqual(after, before, "A privacy cover appeared on the Encrypted Spaces round trip.")
  }

  @MainActor
  func testSettingsStartsWithAppearanceAndShowsNativePermissions() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-lock-window-diagnostics"]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)

    let form = app.collectionViews["screen.settings"]
    XCTAssertTrue(form.waitForExistence(timeout: 5))
    XCTAssertTrue(app.navigationBars["Settings"].exists)
    XCTAssertFalse(app.buttons["files.search.toggle"].isHittable)
    let appearance = app.buttons["settings.appearance-link"]
    let permissions = app.buttons["settings.permissions-link"]
    XCTAssertTrue(appearance.isHittable)
    XCTAssertTrue(permissions.isHittable)
    XCTAssertLessThan(appearance.frame.minY, permissions.frame.minY)
    permissions.tap()

    XCTAssertTrue(app.navigationBars["Permissions"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.descendants(matching: .any)["settings.permissions.camera"].exists)
    XCTAssertTrue(app.descendants(matching: .any)["settings.permissions.photos"].exists)
    XCTAssertTrue(app.staticTexts["settings.permissions.metadata"].exists)
    XCTAssertTrue(nativeLink("Open iOS Settings", in: app).exists)
    let fixture = XCTAttachment(screenshot: app.screenshot())
    fixture.name = "storm-settings-permissions"
    fixture.lifetime = .keepAlways
    add(fixture)
  }

  @MainActor
  func testSecurityHasConnectionToolsWithoutDuplicateAccountControls() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-fresh-compact-settings"]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)
    let settings = app.collectionViews["screen.settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["settings.account.add"].exists)
    let connection = app.buttons["settings.server-connection"]
    for _ in 0..<3 where !connection.isHittable { settings.swipeUp() }
    XCTAssertTrue(connection.isHittable)
    connection.tap()
    XCTAssertTrue(app.navigationBars["Wi-Fi & certificates"].waitForExistence(timeout: 5))
    for id in ["server-connection.test", "server-connection.client-certificate"] {
      let test = app.buttons[id]
      XCTAssertTrue(test.waitForExistence(timeout: 5))
      XCTAssertFalse(test.isEnabled, "Sample accounts must never initiate a network test.")
    }
    let image = XCTAttachment(screenshot: app.screenshot())
    image.name = "storm-settings-connection-synthetic"
    image.lifetime = .keepAlways
    add(image)
    app.navigationBars.buttons["Settings"].tap()
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    settings.swipeUp()
    XCTAssertFalse(app.buttons["settings.account.add"].exists)
    XCTAssertFalse(app.staticTexts["settings.account.display-name"].exists)
  }

  @MainActor
  func testAddAccountUsesFullScreenAndCancelReturnsToAccounts() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-lock-window-diagnostics"]
    app.launch()
    defer { app.terminate() }
    let avatar = app.buttons["files.account-menu"]
    if avatar.waitForExistence(timeout: 5) {
      avatar.tap()
    } else {
      try NavigationJourney.open("accounts", in: app)
    }
    let settings = app.collectionViews["screen.accounts"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    let addAccount = app.buttons["settings.account.add"]
    for _ in 0..<4 where !addAccount.isHittable { settings.swipeUp() }
    XCTAssertTrue(addAccount.isHittable)
    addAccount.tap()

    XCTAssertTrue(app.textFields["login.server"].waitForExistence(timeout: 5))
    XCTAssertFalse(addAccount.isHittable)
    let cancel = app.buttons["login.cancel"]
    XCTAssertTrue(cancel.isHittable)
    cancel.tap()
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    XCTAssertTrue(app.navigationBars["Accounts"].exists)
  }

  @MainActor
  func testDrawerOpensBackupProfilesDirectly() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark"]
    app.launch()
    defer { app.terminate() }
    try NavigationJourney.open("backups", in: app)
    XCTAssertTrue(app.collectionViews["settings.backups.hub"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["settings.backups.empty"].exists)
    XCTAssertFalse(app.buttons["settings.appearance-link"].exists)
    app.buttons["settings.close"].tap()
    XCTAssertTrue(app.buttons["files.account-menu"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testBackupRootRecoversAfterBackgroundWithoutStartingWork() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark"]
    app.launch()
    defer { app.terminate() }
    try NavigationJourney.open("backups", in: app)
    let empty = app.staticTexts["settings.backups.empty"]
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(
      app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["Select an account"].exists)
    let add = app.buttons["settings.backups.folder"]
    XCTAssertTrue(add.exists)
    XCTAssertFalse(add.isEnabled)
    let tabs = app.segmentedControls.firstMatch
    tabs.buttons["Two-way sync"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["settings.sync.empty"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["settings.sync.add"].isEnabled)
    tabs.buttons["Backups"].tap()
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    app.buttons["settings.close"].tap()
    XCTAssertTrue(app.buttons["files.account-menu"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testSettingsGroupsFolderAndCameraBackups() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "dark",
      "--ui-lock-window-diagnostics",
    ]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)

    let settings = app.collectionViews["screen.settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    XCTAssertTrue(settings.staticTexts["settings.security.heading"].exists)
    XCTAssertFalse(app.buttons["settings.backups"].exists)
    XCTAssertFalse(app.buttons["settings.backups.folder"].exists)
    XCTAssertFalse(app.buttons["settings.backups.camera"].exists)
    app.buttons["settings.close"].tap()
    try NavigationJourney.open("backups", in: app)
    XCTAssertTrue(app.navigationBars["Backup & sync"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.collectionViews["settings.backups.hub"].waitForExistence(timeout: 5))
    let folders = app.buttons["settings.backups.folder"]
    let camera = app.buttons["settings.backups.camera"]
    XCTAssertTrue(folders.exists && camera.exists)
    XCTAssertFalse(folders.isEnabled || camera.isEnabled)
    XCTAssertEqual(folders.label, "Add backup")
    XCTAssertTrue(app.staticTexts["settings.backups.empty"].exists)
    XCTAssertTrue(app.buttons["settings.backups.refresh"].exists)
    XCTAssertLessThan(camera.frame.maxY, folders.frame.minY)
    let image = XCTAttachment(screenshot: app.screenshot())
    image.name = "storm-settings-backup-hub"
    image.lifetime = .keepAlways
    add(image)
    let tabs = app.segmentedControls.firstMatch
    tabs.buttons["Two-way sync"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["settings.sync.empty"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["settings.sync.add"].exists)
    XCTAssertFalse(app.buttons["settings.sync.add"].isEnabled)
    XCTAssertFalse(
      folders.exists || camera.exists || app.buttons["settings.backups.refresh"].exists)
    tabs.buttons["Backups"].tap()
    XCTAssertTrue(camera.waitForExistence(timeout: 5))
    XCTAssertTrue(folders.exists)
    app.buttons["settings.close"].tap()
    XCTAssertTrue(app.buttons["files.account-menu"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testTemporaryFilesSettingsShowsScopedCleanupStatus() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark"]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)

    let form = app.collectionViews["screen.settings"]
    XCTAssertTrue(form.waitForExistence(timeout: 5))
    let row = app.buttons["settings.temporary-files-link"]
    for _ in 0..<3 where !row.isHittable { form.swipeUp() }
    XCTAssertTrue(row.isHittable)
    row.tap()
    XCTAssertTrue(app.navigationBars["Temporary local files"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["settings.temporary-files.ready"].exists)
    XCTAssertFalse(app.buttons["settings.temporary-files.retry"].exists)
    let clear = app.buttons["settings.temporary-files.clear"]
    XCTAssertTrue(clear.isHittable)
    clear.tap()
    let confirm = app.buttons["settings.temporary-files.confirm"]
    XCTAssertTrue(confirm.waitForExistence(timeout: 5))
    XCTAssertEqual(confirm.label, "Clear temporary copies")
    XCTAssertFalse(confirm.isEnabled)
    app.buttons["settings.temporary-files.cancel"].tap()
    XCTAssertTrue(clear.waitForExistence(timeout: 5))
    XCTAssertTrue(clear.isHittable)
    XCTAssertFalse(app.staticTexts["settings.temporary-files.result"].exists)
  }

  @MainActor
  func testAppearanceLanguageAtAccessibilityTextSize() throws {
    try auditAppearanceLanguage(expectedSystemSize: "accessibility-extra-large")
  }

  @MainActor
  private func auditAppearanceLanguage(expectedSystemSize: String) throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics",
      "--ui-background-image-picker-test",
    ]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)
    let form = app.collectionViews["screen.settings"]
    XCTAssertTrue(form.waitForExistence(timeout: 10))
    let appearance = app.buttons["settings.appearance-link"]
    for _ in 0..<8 where !appearance.isHittable { form.swipeUp() }
    XCTAssertTrue(appearance.isHittable)
    appearance.tap()
    XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    let appearanceForm = app.collectionViews["screen.appearance"]
    XCTAssertTrue(appearanceForm.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["files.search.toggle"].isHittable)
    XCTAssertFalse(app.staticTexts["files.list-count"].exists)
    let language = nativeLink("Language", in: app)
    let appearanceControls = [appearanceForm.buttons["settings.appearance"], language]
    revealAbout(
      app, form: appearanceForm, anchors: appearanceControls, expectedSize: expectedSystemSize,
      stage: "appearance-language")
    XCTAssertFalse((language.value as? String ?? "").isEmpty)
    capture(
      app, anchors: appearanceControls, expectedSize: expectedSystemSize,
      stage: "appearance-language-before-audit")
    audit(app, expectedSize: expectedSystemSize, stage: "appearance-language")
    capture(
      app, anchors: appearanceControls, expectedSize: expectedSystemSize,
      stage: "appearance-language-after-audit")
  }

  @MainActor
  private func audit(_ app: XCUIApplication, expectedSize: String, stage: String) {
    let previousFailureBehavior = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previousFailureBehavior }
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        let element = issue.element
        let attachment = XCTAttachment(
          string: """
            Synthetic scrolled Settings; expected external system category=\(expectedSize)
            Position: \(stage)
            Type: \(issue.auditType)
            Summary: \(issue.compactDescription)
            Details: \(issue.detailedDescription)
            Element identifier: \(element?.identifier ?? "none")
            Element label: \(element?.label ?? "none")
            Element frame: \(String(describing: element?.frame))
            """)
        attachment.name = "settings-scrolled-\(expectedSize)-\(stage)-audit-issue-synthetic"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        // The caller captures the full geometry outside the active accessibility audit.
        return false
      }
    } catch {
      // Retain every strict audit failure at the selected scroll position.
      XCTFail("The strict scrolled Settings accessibility audit failed at \(stage).")
    }
  }

  @MainActor
  private func revealAbout(
    _ app: XCUIApplication, form: XCUIElement, anchors: [XCUIElement], expectedSize: String,
    stage: String
  ) {
    let previousFailureBehavior = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previousFailureBehavior }
    // Adjust measured distances instead of repeatedly overshooting the section.
    // Eight drags bound both work and the time spent on an unavailable layout.
    for _ in 0..<8 {
      let visible = usableFrame(app, form: form)
      guard visible.width > 0, visible.height > 100 else { break }
      if anchors.allSatisfy({ fullyVisible($0, inside: visible) }) { return }
      let first = anchors[0]
      let last = anchors[anchors.count - 1]
      let movement: CGFloat
      if first.exists && first.frame.minY < visible.minY {
        movement = min(visible.height * 0.4, visible.minY - first.frame.minY + 12)
      } else if last.exists && last.frame.maxY > visible.maxY {
        movement = -min(visible.height * 0.4, last.frame.maxY - visible.maxY + 12)
      } else {
        movement = -visible.height * 0.35
      }
      let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
        CGVector(
          dx: visible.midX - app.frame.minX, dy: visible.midY - app.frame.minY))
      // Release after pausing at the destination to avoid flinging past short corrections.
      start.press(
        forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: movement)),
        withVelocity: .slow, thenHoldForDuration: 0.25)
    }
    // A successful final drag has no next loop iteration to check its result.
    let visible = usableFrame(app, form: form)
    if anchors.allSatisfy({ fullyVisible($0, inside: visible) }) { return }
    capture(app, anchors: anchors, expectedSize: expectedSize, stage: stage + "-visibility-failed")
    XCTFail(
      "The required Settings content group did not become visible above navigation and bottom overlays within eight measured drags."
    )
    // Keep the visibility failure, but still run the strict audit and retain its
    // diagnostics at the reached position rather than hiding an unaudited area.
  }

  @MainActor
  private func usableFrame(_ app: XCUIApplication, form: XCUIElement) -> CGRect {
    let screen = app.frame.intersection(form.frame)
    let top = max(screen.minY, app.navigationBars.firstMatch.frame.maxY)
    // Compact Settings is a modal sheet. The underlying Files dock can remain
    // in the accessibility snapshot, but it does not cover the sheet's Form.
    if FilesBrowserChrome.isCompact(in: app) {
      return CGRect(x: screen.minX, y: top, width: screen.width, height: max(0, screen.maxY - top))
    }
    var bottom = screen.maxY
    let bottomBar = NavigationObstructions.bottomFrame(in: app)
    if !bottomBar.isNull, bottomBar.intersects(screen) {
      bottom = min(bottom, bottomBar.minY)
    }
    // The native26 recording identifies this visual dimming region above the
    // floating tab bar. Use its observed frame when present, not a guessed inset.
    for overlay in app.images.matching(identifier: "AdditionalDimmingOverlay")
      .allElementsBoundByIndex
    where overlay.exists && overlay.frame.intersects(screen) && overlay.frame.minY > top {
      bottom = min(bottom, overlay.frame.minY)
    }
    return CGRect(x: screen.minX, y: top, width: screen.width, height: max(0, bottom - top))
  }

  @MainActor
  private func fullyVisible(_ element: XCUIElement, inside frame: CGRect) -> Bool {
    element.exists && element.isHittable && element.frame.width > 0 && element.frame.height > 0
      && frame.insetBy(dx: -0.5, dy: -0.5).contains(element.frame)
  }

  @MainActor
  private func selectSettings(_ app: XCUIApplication) throws {
    try NavigationJourney.open("settings", in: app)
  }

  @MainActor
  private func capture(
    _ app: XCUIApplication, anchors: [XCUIElement], expectedSize: String, stage: String
  ) {
    XCTAssertTrue(app.launchArguments.contains("--ui-testing"))
    let name = "settings-scrolled-\(expectedSize)-\(stage)-synthetic"
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = name
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let geometry = anchors.map {
      "label=\($0.exists ? $0.label : "missing") frame=\($0.exists ? String(describing: $0.frame) : "missing") hittable=\($0.exists && $0.isHittable)"
    }.joined(separator: "\n")
    let details = XCTAttachment(
      string: """
        Explicit synthetic --ui-testing light mode
        Expected external CI system category=\(expectedSize); see CI observed-category evidence
        Stage=\(stage)
        Usable frame=\(usableFrame(app, form: app.collectionViews.firstMatch))
        \(geometry)
        \(app.debugDescription)
        """)
    details.name = name + "-geometry-hierarchy"
    details.lifetime = .keepAlways
    add(details)
  }
}
