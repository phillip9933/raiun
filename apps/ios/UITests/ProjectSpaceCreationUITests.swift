import XCTest

/// Native sheet interactions only. No host, server permission or request is simulated as accepted.
final class ProjectSpaceCreationUITests: XCTestCase {
  @MainActor
  func testReviewEditAndSubmitPreservesOneNormalizedVerbatimName() {
    continueAfterFailure = false
    let app = launchSheet()
    let name = app.textFields["project-space-create.name"]
    XCTAssertTrue(name.waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["project-space-create.submit"].exists)
    name.tap()
    name.typeText("  [Budget] & 50%  ")
    app.buttons["project-space-create.review"].tap()
    let review = app.descendants(matching: .any)
      .matching(identifier: "project-space-create.review-name").firstMatch
    XCTAssertTrue(review.waitForExistence(timeout: 5))
    XCTAssertTrue(review.label.contains("[Budget] & 50%"))
    app.buttons["project-space-create.edit"].tap()
    XCTAssertTrue(name.waitForExistence(timeout: 5))
    XCTAssertEqual(name.value as? String, "  [Budget] & 50%  ")
    XCTAssertFalse(app.buttons["project-space-create.submit"].exists)
    app.buttons["project-space-create.review"].tap()
    XCTAssertTrue(app.buttons["project-space-create.submit"].waitForExistence(timeout: 5))
    app.buttons["project-space-create.submit"].tap()
    let result = app.staticTexts["project-space-fixture.name"]
    XCTAssertTrue(result.waitForExistence(timeout: 5))
    XCTAssertEqual(result.label, "[Budget] & 50%")
    XCTAssertEqual(app.staticTexts["project-space-fixture.count"].label, "1")
    XCTAssertFalse(app.buttons["project-space-create.submit"].exists)
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = "project-space-sheet-submitted-synthetic"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  func testCancelFromReviewDoesNotSubmit() {
    continueAfterFailure = false
    let app = launchSheet()
    let name = app.textFields["project-space-create.name"]
    XCTAssertTrue(name.waitForExistence(timeout: 10))
    name.tap()
    name.typeText("Cancelled Space")
    app.buttons["project-space-create.review"].tap()
    XCTAssertTrue(app.buttons["project-space-create.submit"].waitForExistence(timeout: 5))
    app.buttons["project-space-create.close"].tap()
    XCTAssertTrue(app.staticTexts["project-space-fixture.cancelled"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.staticTexts["project-space-fixture.count"].label, "0")
    XCTAssertFalse(app.staticTexts["project-space-fixture.name"].exists)
  }

  @MainActor
  private func launchSheet() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-project-space-sheet-test", "--ui-theme", "light",
    ]
    app.launch()
    let open = app.buttons["project-space-fixture.open"]
    XCTAssertTrue(open.waitForExistence(timeout: 10))
    open.tap()
    return app
  }
}
