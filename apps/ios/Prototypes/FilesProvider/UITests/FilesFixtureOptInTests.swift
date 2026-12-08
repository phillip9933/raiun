import XCTest

final class FilesFixtureOptInTests: XCTestCase {
  @MainActor
  func testEnableFixtureLocation() throws {
    continueAfterFailure = false
    executionTimeAllowance = 240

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
    do {
      let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
      if !browse.isSelected { browse.tap() }
      try reachBrowseLocationsRoot(in: files, browse: browse)
    } catch {
      _ = captureFilesIfForeground(files, named: "FilesBrowseRootFailure")
      throw error
    }
    let more = try unique(files.navigationBars.buttons.matching(NSPredicate(
      format: "identifier == %@", "TopOverflowBarButtonItem")), timeout: 5)
    let priorEditButtons = files.buttons.matching(Self.editLabel).count
    more.tap()
    do {
      try selectLocationsEdit(in: files, priorEditButtons: priorEditButtons).tap()
    } catch {
      _ = captureOverflowIfForeground(files)
      throw error
    }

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
  private func reachBrowseLocationsRoot(
    in files: XCUIApplication, browse: XCUIElement
  ) throws {
    if proveBrowseRoot(files, browse: browse, stage: "initial") { return }
    guard isStockLocalFolder(files, browse: browse) else {
      throw FixtureTestError.unprovenBrowseLocationsRoot
    }

    let back = files.navigationBars.buttons.matching(NSPredicate(
      format: "label IN %@", ["Back", "Browse"]))
    let backMatches = back.count
    print("FILES_BROWSE_RECOVERY_V1 namedBackMatches=\(backMatches)")
    guard backMatches <= 1 else { throw FixtureTestError.unprovenBrowseLocationsRoot }
    if backMatches == 1, back.firstMatch.isHittable {
      back.firstMatch.tap()
      if proveBrowseRoot(files, browse: browse, stage: "named-back") { return }
    }

    // The exact stock On My iPhone screen is the only view admitted to this gesture.
    guard isStockLocalFolder(files, browse: browse) else {
      throw FixtureTestError.unprovenBrowseLocationsRoot
    }
    let edge = files.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.38))
    let end = files.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.38))
    edge.press(forDuration: 0.05, thenDragTo: end)
    guard proveBrowseRoot(files, browse: browse, stage: "edge-back") else {
      throw FixtureTestError.unprovenBrowseLocationsRoot
    }
  }

  @MainActor
  private func proveBrowseRoot(
    _ files: XCUIApplication, browse: XCUIElement, stage: String
  ) -> Bool {
    let locations = files.staticTexts.matching(NSPredicate(format: "label == %@", "Locations"))
    _ = locations.firstMatch.waitForExistence(timeout: 4)
    let selected = browse.isSelected
    let header = locations.count
    let navigation = files.navigationBars.matching(identifier: "Browse").count
    // The stock row independently corroborates the Locations view on a compact screen.
    let localRow = stockLocalRows(in: files)
    let proved = selected && header == 1 && (navigation == 1 || localRow)
    print(
      "FILES_BROWSE_ROOT_V1 stage=\(stage) browseSelected=\(selected) locations=\(header) "
        + "browseNav=\(navigation) stockLocalRow=\(localRow) proved=\(proved)"
    )
    return proved
  }

  @MainActor
  private func isStockLocalFolder(_ files: XCUIApplication, browse: XCUIElement) -> Bool {
    guard files.state == .runningForeground, browse.isSelected,
      files.staticTexts.matching(NSPredicate(format: "label == %@", "Locations")).count == 0,
      files.navigationBars.matching(identifier: "Browse").count == 0,
      files.navigationBars.buttons.matching(NSPredicate(
        format: "identifier == %@", "TopOverflowBarButtonItem")).count == 1
    else { return false }
    let titleBars = files.navigationBars.matching(identifier: "On My iPhone").count
    let titles = files.staticTexts.matching(NSPredicate(format: "label == %@", "On My iPhone"))
    return titleBars == 1
      || (titleBars == 0 && titles.count == 1 && titles.firstMatch.isHittable && !stockLocalRows(in: files))
  }

  @MainActor
  private func stockLocalRows(in files: XCUIApplication) -> Bool {
    let name = "On My iPhone"
    let buttons = files.buttons.matching(NSPredicate(format: "label == %@", name))
    let cells = files.cells.containing(.staticText, identifier: name)
    let buttonCount = buttons.count
    let cellCount = cells.count
    return buttonCount <= 1 && cellCount <= 1 && (buttonCount == 1 || cellCount == 1)
  }

  @MainActor
  func testObserveFilesOverflow() throws {
    continueAfterFailure = false
    executionTimeAllowance = 240
    let fixture = XCUIApplication()
    fixture.launchArguments = [
      "--raiun-files-fixture-ui-enable", "83efc813-88af-412c-be90-798e0bcb8109",
    ]
    fixture.launch()
    let status = fixture.staticTexts["fixture-opt-in-status"]
    let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
    var overflowAttempted = false
    var screenshotCaptured = false
    var cleanupAttempted = false
    defer {
      if overflowAttempted && !screenshotCaptured {
        _ = captureOverflowIfForeground(files)
      }
      if !cleanupAttempted {
        _ = cancelObservation(fixture, status: status)
      }
    }
    guard waitForLabel("waiting-for-files-opt-in", on: status, timeout: 15) else {
      throw FixtureTestError.fixtureNotRegistered
    }

    files.activate()
    let browse = try unique(files.tabBars.buttons.matching(identifier: "Browse"), timeout: 8)
    browse.tap()
    let rootBeforeTap = browse.isSelected
      && files.navigationBars.matching(identifier: "Browse").count == 1
    let overflow = try unique(files.navigationBars.buttons.matching(NSPredicate(
      format: "identifier == %@", "TopOverflowBarButtonItem")), timeout: 5)
    overflowAttempted = true
    overflow.tap()
    screenshotCaptured = captureOverflowIfForeground(files)
    if screenshotCaptured {
      recordOverflowState(files, rootBeforeTap: rootBeforeTap, browse: browse)
    }

    cleanupAttempted = true
    let domainAbsent = cancelObservation(fixture, status: status)
    XCTAssertTrue(screenshotCaptured, "Files did not remain foreground for the overflow screenshot.")
    XCTAssertTrue(domainAbsent, "The exact fixture domain absence was not observed.")
  }

  @MainActor
  private func captureOverflowIfForeground(_ files: XCUIApplication) -> Bool {
    captureFilesIfForeground(files, named: "FilesOverflowAfterPublicTap")
  }

  @MainActor
  private func captureFilesIfForeground(_ files: XCUIApplication, named name: String) -> Bool {
    guard files.state == .runningForeground else { return false }
    let attachment = XCTAttachment(
      data: files.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Capture foreground Files state") { activity in
      activity.add(attachment)
    }
    if name == "FilesOverflowAfterPublicTap" {
      print("FILES_OVERFLOW_SCREENSHOT_V1 captured")
    } else {
      print("FILES_BROWSE_ROOT_SCREENSHOT_V1 captured")
    }
    return true
  }

  @MainActor
  private func recordOverflowState(
    _ files: XCUIApplication, rootBeforeTap: Bool, browse: XCUIElement
  ) {
    let types: [(String, XCUIElement.ElementType)] = [
      ("menuItem", .menuItem), ("button", .button), ("cell", .cell), ("staticText", .staticText),
    ]
    var receipt = [
      "browseRootBeforeTap=\(rootBeforeTap)", "browseSelectedAfterTap=\(browse.isSelected)",
      "browseNavAfterTap=\(files.navigationBars.matching(identifier: "Browse").count)",
      "locationsExactAfterTap=\(files.staticTexts.matching(NSPredicate(format: "label == %@", "Locations")).count)",
    ]
    for (name, type) in types {
      let exact = files.descendants(matching: type).matching(Self.editLabel)
      receipt.append("\(name).exactEdit=\(exact.count)")
    }
    print("FILES_OVERFLOW_OBSERVATION_V1 \(receipt.joined(separator: " "))")
  }

  @MainActor
  private func cancelObservation(_ fixture: XCUIApplication, status: XCUIElement) -> Bool {
    guard fixtureIsRunning(fixture) else {
      print("FILES_OVERFLOW_CLEANUP_V1 unverified")
      return false
    }
    fixture.activate()
    let cancel = fixture.buttons["fixture-opt-in-cancel"]
    if cancel.exists && cancel.isEnabled { cancel.tap() }
    let absent = waitForLabel("request-failed-domain-absent", on: status, timeout: 20)
    print("FILES_OVERFLOW_CLEANUP_V1 \(absent ? "exact-domain-absent" : "unverified")")
    return absent
  }

  private static let editLabels = ["Edit", "Edit Locations", "Edit Sidebar"]
  private static let editLabel = NSPredicate(format: "label IN %@", editLabels)

  @MainActor
  private func selectLocationsEdit(
    in files: XCUIApplication, priorEditButtons: Int
  ) throws -> XCUIElement {
    let items = files.descendants(matching: .menuItem).matching(Self.editLabel)
    _ = items.firstMatch.waitForExistence(timeout: 4)
    let menuItems = items.count
    if menuItems == 1, items.firstMatch.isHittable {
      return items.firstMatch
    }
    if menuItems > 1 {
      recordMenuEvidence(in: files, reason: "ambiguous-menu-items", priorEditButtons: priorEditButtons)
      throw FixtureTestError.unresolvedLocationsEdit
    }

    let panelTypes: [XCUIElement.ElementType] = [.menu, .popover, .sheet]
    let panelQueries = panelTypes.map { files.descendants(matching: $0) }
    let panelCount = panelQueries.map(\.count).reduce(0, +)
    guard panelCount <= 4 else {
      recordMenuEvidence(in: files, reason: "too-many-panels", priorEditButtons: priorEditButtons)
      throw FixtureTestError.unresolvedLocationsEdit
    }
    let panels = panelQueries.flatMap { $0.allElementsBoundByIndex }.filter { $0.isHittable }
    if panels.count == 1 {
      let buttons = panels[0].buttons.matching(Self.editLabel)
      let cells = panels[0].cells.matching(Self.editLabel)
      if buttons.count == 1, cells.count == 0, buttons.firstMatch.isHittable {
        return buttons.firstMatch
      }
      if cells.count == 1, buttons.count == 0, cells.firstMatch.isHittable {
        return cells.firstMatch
      }
    } else if panels.isEmpty && menuItems == 0 && priorEditButtons == 0 {
      // Some system menus are flattened into buttons in the accessibility snapshot.
      let buttons = files.buttons.matching(Self.editLabel)
      if buttons.count == 1, buttons.firstMatch.isHittable {
        return buttons.firstMatch
      }
    }

    recordMenuEvidence(in: files, reason: "no-unique-exact-action", priorEditButtons: priorEditButtons)
    throw FixtureTestError.unresolvedLocationsEdit
  }

  @MainActor
  private func recordMenuEvidence(
    in files: XCUIApplication, reason: String, priorEditButtons: Int
  ) {
    let types: [(String, XCUIElement.ElementType)] = [
      ("menuItem", .menuItem), ("button", .button), ("cell", .cell), ("staticText", .staticText),
    ]
    var counts = ["reason=\(reason)", "priorExactEditButtons=\(priorEditButtons)"]
    for (name, type) in types {
      let exact = files.descendants(matching: type).matching(Self.editLabel)
      counts.append("\(name).exactEdit=\(exact.count)")
    }
    counts.append("allowedLabels=\(Self.editLabels.joined(separator: "|"))")
    let message = counts.joined(separator: "\n")
    print("FILES_FIXTURE_MENU_DIAGNOSTIC_V1 \(counts.joined(separator: " "))")
    XCTContext.runActivity(named: "Files overflow menu diagnostics") { activity in
      let attachment = XCTAttachment(string: message)
      attachment.name = "FilesOverflowMenuDiagnostics"
      attachment.lifetime = .keepAlways
      activity.add(attachment)
    }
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
    case fixtureProcessEnded, terminalReceiptMissing, unresolvedLocationsEdit, unprovenBrowseLocationsRoot
  }
}
