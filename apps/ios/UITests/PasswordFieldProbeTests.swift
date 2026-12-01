import XCTest

/// Observes native password UI with synthetic fixtures only; no submitted draft or live account.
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

  @MainActor
  func testPopulatedPasswordNativeOptionsWithoutSubmission() throws {
    continueAfterFailure = false
    guard ProcessInfo.processInfo.environment["IOS_PUBLIC_LINK_DRAFT_PROBE"] == "1" else {
      XCTFail("The populated observation requires the explicit fixed-Boolean draft probe.")
      throw ObservationError.unavailable
    }
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-public-links", "--ui-public-link-draft-probe",
    ]
    app.launch()
    defer { app.terminate() }
    let item = app.buttons["files.item.project-plan"]
    XCTAssertTrue(item.waitForExistence(timeout: 10))
    try requireVisible(item, in: app, stage: "populated-file-unavailable", populated: true)
    item.press(forDuration: 1)
    let sharing = app.buttons["Sharing"]
    XCTAssertTrue(sharing.waitForExistence(timeout: 5))
    try requireVisible(sharing, in: app, stage: "populated-sharing-unavailable", populated: true)
    sharing.tap()
    XCTAssertTrue(app.navigationBars["Sharing"].waitForExistence(timeout: 5))
    let create = app.buttons["Create protected link"]
    XCTAssertTrue(create.waitForExistence(timeout: 10))
    try requireVisible(create, in: app, stage: "populated-form-unavailable", populated: true)
    create.tap()
    XCTAssertTrue(app.navigationBars["Create public link"].waitForExistence(timeout: 5))
    let name = app.textFields["public-link-create.label"]
    try requireVisible(name, in: app, stage: "populated-name-unavailable", populated: true)
    name.tap()
    name.typeText("Review copy\n")
    let fields = app.secureTextFields.matching(identifier: "public-link-create.password")
    guard fields.count == 1 else {
      capture(app, stage: "populated-field-ambiguous", populated: true)
      XCTFail("The observed secure field must be unique; no substitute input was attempted.")
      throw ObservationError.unavailable
    }
    let password = fields.element
    try requireVisible(password, in: app, stage: "populated-input-unavailable", populated: true)
    // Name's Return selects the native secure field, as in the original journey.
    // Do not submit Return: retain the populated field's own native options state.
    capture(app, stage: "populated-focused-before-typing", populated: true)
    XCTAssertTrue(password.isEnabled)
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    password.typeText("Native fixture password!")
    capture(app, stage: "populated-before-field-tap", populated: true)
    guard fields.count == 1 && password.isEnabled else {
      XCTFail("The populated native secure field is no longer unique and enabled.")
      throw ObservationError.unavailable
    }
    try requireVisible(password, in: app, stage: "populated-tap-unavailable", populated: true)
    password.tap()
    capture(app, stage: "populated-after-field-tap", populated: true)
    // Stop here. No menu selection, Return, Create, Copy or Settings action.
  }

  private enum ObservationError: Error { case unavailable }

  @MainActor
  private func requireVisible(
    _ element: XCUIElement, in app: XCUIApplication, stage: String, populated: Bool = false
  ) throws {
    guard element.exists && element.isHittable else {
      capture(app, stage: stage, populated: populated)
      XCTFail("The observed native target is unavailable; no substitute action was attempted.")
      throw ObservationError.unavailable
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String, populated: Bool = false) {
    let flag = populated ? "--ui-public-link-draft-probe" : "--ui-password-layout-probe"
    let input = populated ? "Fixed synthetic input; no password Return" : "No text entry"
    let provenance = XCTAttachment(
      string: """
        Native iOS 18.5 password-field observation; synthetic public-link fixture IOS-012.
        Flags: --ui-testing --ui-theme light --ui-public-links \(flag).
        Stage: \(stage). \(input), draft submission, sockets or live account.
        Native AutoFill settings and production SecureField are unchanged.
        Missing menu or keyboard controls are observations, not password-entry acceptance.
        A strong-password cover or manual-password choice is not assumed.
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
