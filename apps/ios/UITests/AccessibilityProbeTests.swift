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
  func testListSemanticTextAccessibility() throws {
    try auditReference(mode: "list")
  }

  @MainActor
  func testFileRowButtonAccessibility() throws {
    try auditReference(mode: "rows", anchors: ["Synthetic folder", "Folder"])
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
      mode: "browserStandalone", anchors: ["Project plan.pdf", "Search this folder"])
  }

  @MainActor
  func testActualBrowserShellAccessibility() throws {
    try auditReference(mode: "browserShell", anchors: ["Project plan.pdf", "Search this folder"])
  }

  @MainActor
  private func auditReference(
    mode: String, anchors: [String] = ["accessibility.probe.body", "accessibility.probe.caption"]
  ) throws {
    continueAfterFailure = true
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-accessibility-probe", mode,
    ]
    app.launch()
    defer { app.terminate() }
    guard let first = anchors.first, app.staticTexts[first].waitForExistence(timeout: 10),
      anchors.dropFirst().allSatisfy({ app.staticTexts[$0].exists })
    else {
      XCTFail("The synthetic accessibility reference screen did not open.")
      return
    }
    capture(app, mode: mode, stage: "before", anchors: anchors)
    defer { capture(app, mode: mode, stage: "after", anchors: anchors) }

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
      self.capture(app, mode: mode, stage: "issue", anchors: anchors)
      return false
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, mode: String, stage: String, anchors: [String]) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "probe-\(mode)-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    attach(app.debugDescription, name: "probe-\(mode)-\(stage)-hierarchy-synthetic")
    for identifier in anchors {
      let element = app.staticTexts[identifier]
      attach(
        "identifier=\(identifier) frame=\(element.frame)",
        name: "probe-\(mode)-\(stage)-\(identifier)-frame-synthetic")
    }
  }

  @MainActor
  private func attach(_ text: String, name: String) {
    let attachment = XCTAttachment(string: text)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
