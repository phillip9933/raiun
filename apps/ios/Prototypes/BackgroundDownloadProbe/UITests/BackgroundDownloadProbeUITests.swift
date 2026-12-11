import Foundation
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
  func testUIKitGraceAfterHome() throws {
    continueAfterFailure = false
    executionTimeAllowance = 100
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launchArguments = ["--probe-uikit-grace"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let button = app.buttons["uikit-grace.start"]
    XCTAssertTrue(button.waitForExistence(timeout: 10))
    button.tap()
    let status = app.staticTexts["uikit-grace.status"]
    let decision = expectation(
      for: NSPredicate(format: "label == %@ OR label == %@", "armed", "refused"),
      evaluatedWith: status)
    wait(for: [decision], timeout: 5)
    if status.label == "refused" { throw XCTSkip("UIKit returned an invalid assertion.") }
    XCTAssertEqual(status.label, "armed")

    XCUIDevice.shared.press(.home)
    waitWithoutAppInteraction(seconds: 4)
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    XCTAssertEqual(status.label, "completed")
  }

  @MainActor
  func testContinuedProcessingAfterHome() throws {
    continueAfterFailure = false
    executionTimeAllowance = 100
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launchArguments = ["--probe-continued-processing"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

    let receiptView = app.staticTexts["continued-probe.receipt"]
    XCTAssertTrue(receiptView.waitForExistence(timeout: 10))
    XCTAssertEqual(receiptView.label, "No task has been started.")
    app.buttons["continued-probe.start"].tap()

    let decision = expectation(
      for: NSPredicate(
        format:
          "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@",
        "\"submission\":\"accepted\"", "\"outcome\":\"schedulerRefused\"",
        "\"outcome\":\"registrationRefused\"", "\"outcome\":\"unsupportedAvailability\""),
      evaluatedWith: receiptView)
    wait(for: [decision], timeout: 10)

    let firstReceipt = try continuedReceipt(from: receiptView.label)
    attachContinuedReceipt(receiptView.label, name: "continued-processing-submission")
    if let outcome = firstReceipt["outcome"] as? String,
      ["schedulerRefused", "registrationRefused", "unsupportedAvailability"].contains(outcome)
    {
      XCTAssertEqual(firstReceipt["handlerStarted"] as? Bool, false)
      XCTAssertEqual(firstReceipt["completedUnits"] as? Int, 0)
      throw XCTSkip("Scheduler did not admit this synthetic request (\(outcome)).")
    }
    XCTAssertEqual(firstReceipt["submission"] as? String, "accepted")

    XCUIDevice.shared.press(.home)
    // No app query or activation occurs during the bounded background interval.
    waitWithoutAppInteraction(seconds: 30)
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

    let returnedReceipt = app.staticTexts["continued-probe.receipt"]
    let reactivated = expectation(
      for: NSPredicate(
        format: "label CONTAINS %@", "\"pidAtReactivate\":"),
      evaluatedWith: returnedReceipt)
    wait(for: [reactivated], timeout: 10)
    let finalText = returnedReceipt.label
    attachContinuedReceipt(finalText, name: "continued-processing-final")
    let final = try continuedReceipt(from: finalText)
    XCTAssertEqual(final["outcome"] as? String, "continued")
    XCTAssertEqual(final["registration"] as? String, "registered")
    XCTAssertEqual(final["submission"] as? String, "accepted")
    XCTAssertEqual(final["handlerStarted"] as? Bool, true)
    XCTAssertEqual(final["totalUnits"] as? Int, 80)
    XCTAssertEqual(final["completedUnits"] as? Int, 80)
    XCTAssertGreaterThan(final["backgroundUnits"] as? Int ?? 0, 0)
    XCTAssertEqual(final["measuredBytes"] as? Int, 80 * 1_048_576 + 79 * 32)

    let backgroundAt = final["backgroundAtUptimeNanoseconds"] as? UInt64 ?? 0
    let finishedAt = final["finishedAtUptimeNanoseconds"] as? UInt64 ?? 0
    let reactivatedAt = final["reactivatedAtUptimeNanoseconds"] as? UInt64 ?? 0
    XCTAssertLessThan(backgroundAt, finishedAt)
    XCTAssertLessThan(finishedAt, reactivatedAt)

    let submitPID = final["pidAtSubmit"] as? Int ?? -1
    XCTAssertEqual(final["pidAtHandler"] as? Int, submitPID)
    XCTAssertEqual(final["pidAtFinish"] as? Int, submitPID)
    XCTAssertEqual(final["pidAtReactivate"] as? Int, submitPID)
  }

  @MainActor
  private func continuedReceipt(from text: String) throws -> [String: Any] {
    guard let data = text.data(using: .utf8),
      let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw NSError(domain: "ContinuedProbeReceipt", code: 1) }
    return receipt
  }

  @MainActor
  private func attachContinuedReceipt(_ text: String, name: String) {
    let attachment = XCTAttachment(string: text)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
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

  @MainActor
  func testHeldHTTPSDownloadAfterHome() async throws {
    continueAfterFailure = false
    executionTimeAllowance = 120
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launchArguments = ["--probe-held-https"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let admit = app.buttons["Admit synthetic account"]
    XCTAssertTrue(admit.waitForExistence(timeout: 5))
    admit.tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: admitted"].waitForExistence(timeout: 5))
    app.buttons["Response, normal"].tap()
    app.buttons["held"].tap()
    XCTAssertTrue(app.buttons["Response, held"].waitForExistence(timeout: 5))
    app.buttons["Queue one download"].tap()
    XCTAssertTrue(app.staticTexts["Queued a synthetic download."].waitForExistence(timeout: 5))

    // This control session runs in the XCTest runner, outside the probe app.
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 5
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    let fixture = URLSession(configuration: config)
    defer { fixture.invalidateAndCancel() }
    let ready = URL(string: "https://127.0.0.1:18765/held-ready")!
    var accepted = false
    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
      let (_, response) = try await fixture.data(from: ready)
      if (response as? HTTPURLResponse)?.statusCode == 204 {
        accepted = true
        break
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    XCTAssertTrue(accepted, "Background daemon did not reach the held fixture.")
    XCUIDevice.shared.press(.home)
    let backgroundDeadline = ContinuousClock.now + .seconds(8)
    while app.state == .runningForeground, ContinuousClock.now < backgroundDeadline {
      try await Task.sleep(for: .milliseconds(100))
    }
    let backgroundState = app.state
    XCTAssertTrue(backgroundState == .runningBackground || backgroundState == .runningBackgroundSuspended)

    var release = URLRequest(url: URL(string: "https://127.0.0.1:18765/release-held")!)
    release.httpMethod = "POST"
    let (_, response) = try await fixture.data(for: release)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
    try await Task.sleep(for: .seconds(15))
    // Never foreground the app. The outer runner checks the event log and durable stage.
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
  func testLocalTLSBackgroundControlWhileActive() {
    continueAfterFailure = false
    executionTimeAllowance = 120
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launchArguments = ["--probe-local-tls-control"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    app.buttons["Admit synthetic account"].tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: admitted"].waitForExistence(timeout: 5))
    app.buttons["Run local TLS control"].tap()
    let terminal = app.staticTexts.matching(
      NSPredicate(format: "label BEGINSWITH %@", "Local TLS background=")
    ).firstMatch
    XCTAssertTrue(terminal.waitForExistence(timeout: 75))
    XCTAssertEqual(terminal.label, "Local TLS background=verified")
    XCTAssertEqual(app.state, .runningForeground)
  }

  @MainActor
  func testDurableTLSNormalWhileActive() {
    continueAfterFailure = false
    executionTimeAllowance = 120
    let app = XCUIApplication(bundleIdentifier: "app.raiun.scratch.background-download-probe")
    app.launchArguments = ["--probe-durable-tls-normal"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    app.buttons["Admit synthetic account"].tap()
    XCTAssertTrue(app.staticTexts["Synthetic account: admitted"].waitForExistence(timeout: 5))
    app.buttons["Queue one download"].tap()
    let terminal = app.staticTexts.matching(
      NSPredicate(format: "label BEGINSWITH %@", "Durable TLS transport:")
    ).firstMatch
    XCTAssertTrue(terminal.waitForExistence(timeout: 70), "No durable TLS terminal callback observed.")
    XCTAssertEqual(terminal.label, "Durable TLS transport: success")
    XCTAssertEqual(app.state, .runningForeground)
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
