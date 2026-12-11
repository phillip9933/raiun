import XCTest

/// Controlled synthetic screens isolate content from native navigation wrappers.
/// These audits supplement the product audits and never filter their findings.
final class AccessibilityProbeTests: XCTestCase {
  @MainActor
  func testPlainSemanticTextAccessibility() throws {
    try auditReference(mode: "plain")
  }

  @MainActor
  func testNavigationSemanticTextAccessibility() throws {
    try auditReference(mode: "navigation")
  }

  @MainActor
  func testTabbedNavigationSemanticTextAccessibility() throws {
    try auditReference(mode: "tabs")
  }

  @MainActor
  func testCompactDockAccessibility() throws {
    try auditReference(
      mode: "dock",
      buttons: [
        "navigation.recents", "navigation.favorites", "navigation.personal",
        "navigation.shares", "navigation.spaces",
      ])
  }

  @MainActor
  func testListSemanticTextAccessibility() throws {
    try auditReference(mode: "list")
  }

  @MainActor
  func testFileRowButtonAccessibility() throws {
    try auditReference(mode: "rows", anchors: ["Synthetic folder", "Folder"])
  }

  @MainActor
  func testDynamicSingleFolderRowAccessibility() throws {
    try auditReference(mode: "rowsOneDynamic", anchors: ["Synthetic folder", "Folder"])
  }

  @MainActor
  func testDynamicSingleLongNotesRowAccessibility() throws {
    try auditReference(mode: "rowsOneNotes", anchors: ["Meeting notes – November.txt", "9 KB"])
  }

  @MainActor
  func testFiveFileRowsWithoutIdentifiersAccessibility() throws {
    try auditReference(mode: "rowsFivePlain", anchors: fiveRowAnchors)
  }

  @MainActor
  func testFiveFileRowsWithIdentifiersAccessibility() throws {
    try auditReference(mode: "rowsFiveIdentified", anchors: fiveRowAnchors)
  }

  private var fiveRowAnchors: [String] {
    [
      "Documents", "Photos", "Autumn in Kyoto.jpg", "Meeting notes – November.txt",
      "Project plan.pdf", "5.1 MB",
    ]
  }

  @MainActor
  func testSearchAndToolbarAccessibility() throws {
    try auditReference(mode: "search")
  }

  @MainActor
  func testActualBrowserStandaloneAccessibility() throws {
    try auditReference(
      mode: "browserStandalone", anchors: ["Project plan.pdf"], buttons: ["files.search.toggle"])
  }

  @MainActor
  func testActualBrowserShellAccessibility() throws {
    try auditReference(
      mode: "browserShell", anchors: ["Project plan.pdf"], buttons: ["files.search.toggle"])
  }

  @MainActor
  func testActualSettingsAccountsSectionAccessibility() throws {
    try auditReference(
      mode: "settingsAccounts",
      anchors: ["Accounts", "Alex Morgan", "Server: cloud.example.invalid"],
      buttons: ["Add account", "Remove Alex Morgan"])
  }

  @MainActor
  func testActualSettingsAppearanceSectionAccessibility() throws {
    try auditReference(
      mode: "settingsAppearance", anchors: ["Theme and language"],
      buttons: ["settings.appearance"], links: ["Language"])
  }

  @MainActor
  func testActualSettingsAboutSectionAccessibility() throws {
    try auditReference(
      mode: "settingsAbout",
      anchors: ["About", "An independent OpenCloud client.", "Licensed under AGPL-3.0-only."],
      links: ["Source and support"])
  }

  @MainActor
  private func auditReference(
    mode: String, anchors: [String] = ["accessibility.probe.body", "accessibility.probe.caption"],
    buttons: [String] = [], links: [String] = []
  ) throws {
    continueAfterFailure = true
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-accessibility-probe", mode,
    ]
    app.launch()
    defer { app.terminate() }
    guard let first = anchors.first, referenceText(first, in: app).waitForExistence(timeout: 10),
      anchors.dropFirst().allSatisfy({ referenceText($0, in: app).exists })
        && buttons.allSatisfy({ app.buttons[$0].exists })
        && links.allSatisfy({ nativeLink($0, in: app).exists })
    else {
      XCTFail("The synthetic accessibility reference screen did not open.")
      return
    }
    capture(app, mode: mode, stage: "before", anchors: anchors, buttons: buttons, links: links)
    defer {
      capture(app, mode: mode, stage: "after", anchors: anchors, buttons: buttons, links: links)
    }

    var capturedIssue = false
    try app.performAccessibilityAudit(for: .all) { issue in
      let element = issue.element
      let details = """
        Synthetic accessibility reference: \(mode)
        Type: \(issue.auditType)
        Summary: \(issue.compactDescription)
        Details: \(issue.detailedDescription)
        Element identifier: \(element?.identifier ?? "none")
        Element label: \(element?.label ?? "none")
        Element frame: \(String(describing: element?.frame))
        """
      self.attach(details, name: "probe-\(mode)-audit-issue-synthetic")
      if !capturedIssue {
        capturedIssue = true
        self.capture(
          app, mode: mode, stage: "issue", anchors: anchors, buttons: buttons, links: links)
      }
      return false
    }
  }

  @MainActor
  private func capture(
    _ app: XCUIApplication, mode: String, stage: String, anchors: [String], buttons: [String],
    links: [String]
  ) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "probe-\(mode)-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    attach(app.debugDescription, name: "probe-\(mode)-\(stage)-hierarchy-synthetic")
    for identifier in anchors {
      let element = referenceText(identifier, in: app)
      attach(
        "identifier=\(identifier) frame=\(element.frame)",
        name: "probe-\(mode)-\(stage)-\(identifier)-frame-synthetic")
    }
    for label in buttons {
      let element = app.buttons[label]
      attach(
        "label=\(label) frame=\(element.frame) enabled=\(element.isEnabled) hittable=\(element.isHittable)",
        name: "probe-\(mode)-\(stage)-\(label)-button-frame-synthetic")
    }
    for label in links {
      let element = nativeLink(label, in: app)
      attach(
        "label=\(label) frame=\(element.frame) enabled=\(element.isEnabled) hittable=\(element.isHittable)",
        name: "probe-\(mode)-\(stage)-\(label)-link-frame-synthetic")
    }
  }

  @MainActor
  private func referenceText(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
    if ["Accounts", "Theme and language", "About"].contains(identifier) {
      // The real Form header is uppercase on iOS 18 and title case on iOS 26.
      return app.staticTexts.matching(
        NSPredicate(format: "label == %@ OR label == %@", identifier, identifier.uppercased())
      ).firstMatch
    }
    return app.staticTexts[identifier]
  }

  @MainActor
  private func attach(_ text: String, name: String) {
    let attachment = XCTAttachment(string: text)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
