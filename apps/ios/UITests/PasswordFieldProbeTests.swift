import XCTest

/// Observes native password UI only. No text entry, create request or live account.
final class PasswordFieldProbeTests: XCTestCase {
  @MainActor
  func testProtectedPasswordNativeTapAndLongPress() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-public-links", "--ui-password-layout-probe",
    ]
    app.launch()
    defer { app.terminate() }
    let item = app.buttons["files.item.project-plan"]
    XCTAssertTrue(item.waitForExistence(timeout: 10))
    try requireVisible(item, in: app, stage: "file-unavailable")
    item.press(forDuration: 1)
    let sharing = app.buttons["Sharing"]
    XCTAssertTrue(sharing.waitForExistence(timeout: 5))
    try requireVisible(sharing, in: app, stage: "sharing-unavailable")
    sharing.tap()
    XCTAssertTrue(app.navigationBars["Sharing"].waitForExistence(timeout: 5))
    let create = app.buttons["Create protected link"]
    XCTAssertTrue(create.waitForExistence(timeout: 10))
    try requireVisible(create, in: app, stage: "form-entry-unavailable")
    create.tap()
    XCTAssertTrue(app.navigationBars["Create public link"].waitForExistence(timeout: 5))
    let password = app.secureTextFields["public-link-create.password"]
    XCTAssertTrue(password.waitForExistence(timeout: 5))
    try requireVisible(password, in: app, stage: "password-unavailable")
    XCTAssertTrue(password.isEnabled)
    XCTAssertFalse(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "before-password-tap")
    password.tap()
    capture(app, stage: "after-password-tap")
    try requireVisible(password, in: app, stage: "password-long-press-unavailable")
    password.press(forDuration: 1)
    capture(app, stage: "after-password-long-press")

    // Use only the observed app Cancel control. Do not guess a system menu item
    // or tap again if a native overlay intercepts this single cancellation.
    let cancel = app.buttons["public-link-create.cancel"]
    guard cancel.exists && cancel.isHittable else {
      capture(app, stage: "direct-cancel-unavailable")
      XCTFail("Native password options cover the direct Cancel control; observation stopped.")
      throw ObservationError.unavailable
    }
    cancel.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: cancel)
    let result = XCTWaiter.wait(for: [dismissed], timeout: 5)
    capture(app, stage: "after-single-cancel")
    XCTAssertEqual(
      result, .completed, "The single direct Cancel action must dismiss the form.")
    XCTAssertTrue(app.navigationBars["Sharing"].exists)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
  }

  @MainActor
  func testEmptyPasswordAutoFillMenuOptionsWithoutEntry() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-public-links", "--ui-password-layout-probe",
    ]
    app.launch()
    defer { app.terminate() }
    let item = app.buttons["files.item.project-plan"]
    XCTAssertTrue(item.waitForExistence(timeout: 10))
    try requireVisible(item, in: app, stage: "file-unavailable")
    item.press(forDuration: 1)
    let sharing = app.buttons["Sharing"]
    XCTAssertTrue(sharing.waitForExistence(timeout: 5))
    try requireVisible(sharing, in: app, stage: "sharing-unavailable")
    sharing.tap()
    XCTAssertTrue(app.navigationBars["Sharing"].waitForExistence(timeout: 5))
    let create = app.buttons["Create protected link"]
    XCTAssertTrue(create.waitForExistence(timeout: 10))
    try requireVisible(create, in: app, stage: "form-entry-unavailable")
    create.tap()
    XCTAssertTrue(app.navigationBars["Create public link"].waitForExistence(timeout: 5))
    let password = app.secureTextFields["public-link-create.password"]
    XCTAssertTrue(password.waitForExistence(timeout: 5))
    try requireVisible(password, in: app, stage: "password-unavailable")
    XCTAssertTrue(password.isEnabled)
    XCTAssertFalse(app.buttons["public-link-create.submit"].isEnabled)
    capture(app, stage: "before-password-tap")
    password.tap()
    capture(app, stage: "after-password-tap")
    try requireVisible(password, in: app, stage: "password-long-press-unavailable")
    password.press(forDuration: 1)
    capture(app, stage: "after-password-long-press")

    let choices = app.menuItems.matching(NSPredicate(format: "label == %@", "AutoFill"))
    guard choices.count == 1 else {
      capture(app, stage: "autofill-menu-item-unavailable")
      XCTFail("The observed AutoFill MenuItem must be unique; no substitute action was attempted.")
      throw ObservationError.unavailable
    }
    let autofill = choices.element
    try requireVisible(autofill, in: app, stage: "autofill-menu-item-unavailable")
    capture(app, stage: "before-autofill-selection")
    autofill.tap()
    capture(app, stage: "after-autofill-selection")

    let cancel = app.buttons["public-link-create.cancel"]
    guard cancel.exists && cancel.isHittable else {
      capture(app, stage: "options-direct-cancel-unavailable")
      XCTFail("Native options cover the known app Cancel control; observation stopped.")
      throw ObservationError.unavailable
    }
    cancel.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: cancel)
    let result = XCTWaiter.wait(for: [dismissed], timeout: 5)
    capture(app, stage: "after-single-options-cancel")
    XCTAssertEqual(result, .completed, "The single known app Cancel action must dismiss the form.")
    XCTAssertTrue(app.navigationBars["Sharing"].exists)
    XCTAssertTrue(app.staticTexts["Existing team link"].exists)
    XCTAssertFalse(app.buttons["Copy link"].exists)
  }

  private enum ObservationError: Error { case unavailable }

  @MainActor
  private func requireVisible(
    _ element: XCUIElement, in app: XCUIApplication, stage: String
  ) throws {
    guard element.exists && element.isHittable else {
      capture(app, stage: stage)
      XCTFail("The observed native target is unavailable; no substitute action was attempted.")
      throw ObservationError.unavailable
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    let provenance = XCTAttachment(
      string: """
        Native iOS 18.5 password-field observation; synthetic public-link fixture IOS-012.
        Flags: --ui-testing --ui-theme light --ui-public-links --ui-password-layout-probe.
        Stage: \(stage). No text entry, draft submission, sockets or live account.
        Native AutoFill settings and production SecureField are unchanged.
        Missing menu or keyboard controls are observations, not password-entry acceptance.
        """)
    provenance.name = "password-field-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let image = XCTAttachment(screenshot: app.screenshot())
    image.name = "password-field-\(stage)-native-synthetic"
    image.lifetime = .keepAlways
    add(image)
    let tree = XCTAttachment(string: app.debugDescription)
    tree.name = "password-field-\(stage)-hierarchy-synthetic"
    tree.lifetime = .keepAlways
    add(tree)
  }
}
