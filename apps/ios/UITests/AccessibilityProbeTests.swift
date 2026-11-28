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
  private func auditReference(mode: String) throws {
    continueAfterFailure = true
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-accessibility-probe", mode,
    ]
    app.launch()
    defer { app.terminate() }
    guard app.staticTexts["accessibility.probe.body"].waitForExistence(timeout: 10),
      app.staticTexts["accessibility.probe.caption"].exists
    else {
      XCTFail("The synthetic accessibility reference screen did not open.")
      return
    }
    capture(app, mode: mode, stage: "before")
    defer { capture(app, mode: mode, stage: "after") }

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
      self.capture(app, mode: mode, stage: "issue")
      return false
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, mode: String, stage: String) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "probe-\(mode)-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    attach(app.debugDescription, name: "probe-\(mode)-\(stage)-hierarchy-synthetic")
    for identifier in ["accessibility.probe.body", "accessibility.probe.caption"] {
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
