import XCTest

// Run each method against a fresh disposable
// Simulator app container. The runner must also validate the durable receipt.
final class BackgroundDownloadProbeUITests: XCTestCase {
  @MainActor
  private func launchProbe() -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launch()
    return app
  }

  @MainActor
  func testAdmitAndQueueNormalDownload() throws {
    let app = launchProbe()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let admit = app.buttons["Admit synthetic account"]
    XCTAssertTrue(admit.waitForExistence(timeout: 10))
    admit.tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: admitted"].waitForExistence(timeout: 5))
    app.buttons["Check foreground loopback"].tap()
    XCTAssertTrue(app.staticTexts["Foreground loopback verified."].waitForExistence(timeout: 10))
    // A fresh launch defaults to the fixed normal route. No URL input exists.
    app.buttons["Queue one download"].tap()
    waitWithoutAppInteraction(seconds: 20)
    attachForegroundEvidence(app, name: "normal-after-hold")
    // UI status is advisory: URLSession's drain event can replace stage status.
    // The runner must fail unless verify_container.py normal proves the result.
  }

  @MainActor
  func testRetireSlowDownloadAndLeaveForeground() throws {
    let app = launchProbe()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let admit = app.buttons["Admit synthetic account"]
    XCTAssertTrue(admit.waitForExistence(timeout: 10))
    admit.tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: admitted"].waitForExistence(timeout: 5))
    // Use the existing native Form picker; do not introduce a launch bypass.
    let response = app.buttons["Response, normal"]
    XCTAssertTrue(response.waitForExistence(timeout: 5))
    response.tap()
    let slow = app.buttons["slow"]
    XCTAssertTrue(slow.waitForExistence(timeout: 5))
    slow.tap()
    XCTAssertTrue(app.buttons["Response, slow"].waitForExistence(timeout: 5))
    app.buttons["Queue one download"].tap()
    XCTAssertTrue(app.staticTexts["Queued a synthetic download."].waitForExistence(timeout: 5))
    app.buttons["Retire synthetic account"].tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: retired"].waitForExistence(timeout: 5))
    XCUIDevice.shared.press(.home)
    // No app query, activation, delegate call or foreground execution during hold.
    waitWithoutAppInteraction(seconds: 20)
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    attachForegroundEvidence(app, name: "retired-slow-after-home-hold")
    // The runner must fail unless verify_container.py slow proves denied/no stage.
    // Returning here is deliberate and does not establish an OS relaunch.
  }

  private func waitWithoutAppInteraction(seconds: TimeInterval) {
    let elapsed = XCTestExpectation(description: "Bounded native fixture hold")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { elapsed.fulfill() }
    wait(for: [elapsed], timeout: seconds + 5)
  }

  @MainActor
  private func attachForegroundEvidence(_ app: XCUIApplication, name: String) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = name
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = name + "-hierarchy"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  func testPinnedHttpsTransportControl() {
    continueAfterFailure = false
    executionTimeAllowance = 120
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launchArguments = ["--probe-pinned-https"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let admit = app.buttons["Admit synthetic account"]
    XCTAssertTrue(admit.waitForExistence(timeout: 10))
    admit.tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: admitted"].waitForExistence(timeout: 5))
    let control = app.buttons["Run pinned HTTPS control"]
    XCTAssertTrue(control.waitForExistence(timeout: 5))
    control.tap()
    let terminal = app.staticTexts.matching(
      NSPredicate(format: "label BEGINSWITH %@", "HTTPS comparison foreground=")
    ).firstMatch
    let completed = terminal.waitForExistence(timeout: 80)
    let image = XCTAttachment(screenshot: app.screenshot())
    image.name = "pinned-https-active-simulator"
    image.lifetime = .keepAlways
    add(image)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "pinned-https-active-simulator-hierarchy"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
    XCTAssertTrue(completed)
    XCTAssertEqual(terminal.label, "HTTPS comparison foreground=verified background=verified")
    XCTAssertEqual(app.state, .runningForeground)
  }
}
