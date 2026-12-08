import XCTest

final class FilesFixtureOptInTests: XCTestCase {
  @MainActor
  func testEnableFixtureLocation() throws {
    continueAfterFailure = false
    executionTimeAllowance = 150

    let fixture = XCUIApplication()
    fixture.launchArguments = [
      "--raiun-files-fixture-ui-enable", "83efc813-88af-412c-be90-798e0bcb8109",
    ]
    fixture.launch()
    let status = fixture.staticTexts["fixture-opt-in-status"]
    var cleanupObserved = false
    defer {
      if !cleanupObserved && fixtureIsRunning(fixture) {
        fixture.activate()
        let cancel = fixture.buttons["fixture-opt-in-cancel"]
        if cancel.exists && cancel.isEnabled { cancel.tap() }
        _ = waitForTerminal(status, timeout: 20)
      }
    }
    guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
      throw FixtureTestError.fixtureNotRegistered
    }

    let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
    files.activate()
    let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
    browse.tap()
    let more = try unique(files.navigationBars.buttons.matching(NSPredicate(
      format: "label == %@ OR label == %@", "More", "More Options")), timeout: 5)
    more.tap()
    try unique(files.buttons.matching(identifier: "Edit"), timeout: 5).tap()

    let name = "Raiun Files Rehearsal"
    let labelledSwitch = files.switches.matching(identifier: name)
    let toggle: XCUIElement
    if labelledSwitch.firstMatch.waitForExistence(timeout: 4) {
      toggle = try unique(labelledSwitch, timeout: 0)
    } else {
      let row = try unique(files.cells.containing(.staticText, identifier: name), timeout: 4)
      toggle = try unique(row.switches, timeout: 3)
    }
    guard toggle.value as? String == "0" else {
      throw FixtureTestError.unknownInitialSwitchState
    }
    toggle.tap()
    let enabled = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
    guard XCTWaiter.wait(for: [enabled], timeout: 5) == .completed else {
      throw FixtureTestError.fixtureSwitchDidNotEnable
    }
    try unique(files.buttons.matching(identifier: "Done"), timeout: 5).tap()

    guard fixtureIsRunning(fixture) else { throw FixtureTestError.fixtureProcessEnded }
    fixture.activate()
    try unique(fixture.buttons.matching(identifier: "fixture-opt-in-continue"), timeout: 5).tap()
    guard waitForTerminal(status, timeout: 55) else {
      throw FixtureTestError.terminalReceiptMissing
    }
    cleanupObserved = status.label == "completed-and-removed"
      || status.label == "request-failed-domain-absent"
    XCTAssertEqual(status.label, "completed-and-removed")
  }

  @MainActor
  private func fixtureIsRunning(_ fixture: XCUIApplication) -> Bool {
    fixture.state == .runningForeground || fixture.state == .runningBackground
      || fixture.state == .runningBackgroundSuspended
  }

  @MainActor
  private func unique(_ query: XCUIElementQuery, timeout: TimeInterval) throws -> XCUIElement {
    let first = query.firstMatch
    let found = timeout > 0 ? first.waitForExistence(timeout: timeout) : first.exists
    guard found, query.count == 1 else {
      throw FixtureTestError.nonUniqueControl(query.count)
    }
    return first
  }

  @MainActor
  private func waitForLabel(_ label: String, on element: XCUIElement, timeout: TimeInterval)
    -> Bool
  {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label == %@", label), object: element)
    return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
  }

  @MainActor
  private func waitForTerminal(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(
        format: "label IN %@", ["completed-and-removed", "request-failed-domain-absent", "cleanup-failed"]),
      object: element)
    return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
  }

  private enum FixtureTestError: Error {
    case nonUniqueControl(Int)
    case fixtureNotRegistered, unknownInitialSwitchState, fixtureSwitchDidNotEnable
    case fixtureProcessEnded, terminalReceiptMissing
  }
}
