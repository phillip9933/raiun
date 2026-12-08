import CoreGraphics
import XCTest

/// Adds scrolled Settings coverage without replacing the original top audit.
/// CI selects the accessibility variant only after changing and observing the
/// Simulator system category; expected labels below are not observed categories.
final class SettingsJourneyTests: XCTestCase {
  @MainActor
  func testScrolledAboutUpperAtDefaultTextSize() throws {
    try auditScrolledAbout(expectedSystemSize: "large", onlyGroup: .upper)
  }

  @MainActor
  func testScrolledAboutLowerAtDefaultTextSize() throws {
    try auditScrolledAbout(expectedSystemSize: "large", onlyGroup: .lower)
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

  @MainActor
  func testAboutAndLanguageAtMaximumTextSize() throws {
    continueAfterFailure = false
    let expectedSize = "accessibility-extra-extra-extra-large"
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light"]
    app.launch()
    defer { app.terminate() }
    try selectSettings(app)
    let form = app.collectionViews["screen.settings"]
    XCTAssertTrue(form.waitForExistence(timeout: 10))
    let about = app.staticTexts.matching(
      NSPredicate(format: "label == %@ OR label == %@", "About", "ABOUT")
    ).firstMatch
    let language = nativeLink("Language", in: app)
    for (stage, element) in [("maximum-about", about), ("maximum-language", language)] {
      revealAbout(app, form: form, anchors: [element], expectedSize: expectedSize, stage: stage)
      XCTAssertTrue(fullyVisible(element, inside: usableFrame(app, form: form)))
      capture(app, anchors: [element], expectedSize: expectedSize, stage: stage)
    }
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
      nativeLink("Language", in: app),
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
    let top = max(screen.minY, app.navigationBars["Settings"].frame.maxY)
    var bottom = screen.maxY
    for bar in app.tabBars.allElementsBoundByIndex where bar.exists && bar.frame.intersects(screen)
    {
      bottom = min(bottom, bar.frame.minY)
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
    enum NavigationError: Error { case unavailable }
    let query = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ OR (elementType == %d AND label == %@)",
        "navigation.settings", XCUIElement.ElementType.button.rawValue, "Settings"))
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        query.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
      }, object: nil)
    let state = XCTWaiter.wait(for: [ready], timeout: 10)
    let controls = query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    guard state == .completed, let selected = controls.last,
      controls.allSatisfy({ $0.frame == selected.frame })
    else {
      XCTFail("No unique hittable Settings destination.")
      throw NavigationError.unavailable
    }
    selected.tap()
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
        Usable frame=\(usableFrame(app, form: app.collectionViews["screen.settings"]))
        \(geometry)
        \(app.debugDescription)
        """)
    details.name = name + "-geometry-hierarchy"
    details.lifetime = .keepAlways
    add(details)
  }
}
