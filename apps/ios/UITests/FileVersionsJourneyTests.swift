import Foundation
import XCTest

/// Native views and real Graph/DAV parsers over explicitly gated in-memory responses.
final class FileVersionsJourneyTests: XCTestCase {
  @MainActor
  func testListRefreshAndClosePreserveFiles() throws {
    let app = try launch("populated")
    defer { app.terminate() }
    let original = try open(app)
    try checkPopulated(app)
    capture(app, stage: "populated-functional")
    app.buttons["file-versions.refresh"].tap()
    XCTAssertTrue(app.staticTexts["file-versions.empty"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
    XCTAssertFalse(app.staticTexts["file-versions.error"].exists)
    capture(app, stage: "refreshed-empty-functional")
    try close(app, original: original)
  }

  @MainActor
  func testGridContextMenuOpensSameReadOnlyHistory() throws {
    let app = try launch("empty")
    defer { app.terminate() }
    try FilesToolbarNavigation.openViewAndHistory(in: app)
    let grid = app.buttons["Grid view"]
    XCTAssertTrue(grid.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "files.view-toggle").count, 1)
    grid.tap()
    try requireGridMenuDismissed(app, stage: "grid-context")
    let original = try open(app, grid: true)
    XCTAssertTrue(app.staticTexts["file-versions.empty"].waitForExistence(timeout: 10))
    capture(app, stage: "grid-empty-functional")
    try close(app, original: original, grid: true)
  }

  @MainActor
  func testGridActionsCancelThenHistoryPreservesFiles() throws {
    let app = try launch("empty")
    defer { app.terminate() }
    try FilesToolbarNavigation.openViewAndHistory(in: app)
    let grid = app.buttons["Grid view"]
    XCTAssertTrue(grid.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "files.view-toggle").count, 1)
    XCTAssertTrue(grid.isEnabled)
    XCTAssertTrue(grid.isHittable)
    grid.tap()
    try requireGridMenuDismissed(app, stage: "grid-actions")
    let original = try openActionsDialog(app, grid: true)
    try dismissActionsDialog(app)
    XCTAssertFalse(app.navigationBars["Version history"].exists)
    let item = app.buttons["files.item.project-plan"]
    try revealFile(item, app: app, grid: true)
    XCTAssertEqual(item.label, original)
    capture(app, stage: "grid-actions-cancelled-files-unchanged")
    let reopened = try openUsingActions(app, grid: true)
    XCTAssertEqual(reopened, original)
    XCTAssertTrue(app.staticTexts["file-versions.empty"].waitForExistence(timeout: 10))
    capture(app, stage: "grid-actions-empty-functional")
    try close(app, original: original, grid: true)
  }

  @MainActor
  private func dismissActionsDialog(_ app: XCUIApplication) throws {
    let cancel = app.buttons["files.actions.cancel"]
    let dismissRegions = app.otherElements.matching(identifier: "PopoverDismissRegion")
    if dismissRegions.count > 0 {
      let popovers = app.popovers
      guard dismissRegions.count == 1, popovers.count == 1 else {
        capture(app, stage: "actions-dismissal-ambiguous")
        XCTFail("Native Actions dismissal must have one popover and dismiss region.")
        throw JourneyError.unavailable
      }
      let region = dismissRegions.element(boundBy: 0)
      let popover = popovers.element(boundBy: 0)
      XCTAssertTrue(app.sheets["Actions"].exists)
      XCTAssertTrue(region.isEnabled)
      XCTAssertTrue(region.isHittable)
      let bounds = app.frame.intersection(region.frame)
      let popup = popover.frame
      guard
        [
          bounds.minX, bounds.minY, bounds.width, bounds.height,
          popup.minX, popup.minY, popup.width, popup.height,
        ].allSatisfy({ $0.isFinite }),
        bounds.width > 32, bounds.height > 32, popup.width > 0, popup.height > 0
      else {
        XCTFail("Native Actions dismissal geometry must be finite and visible.")
        throw JourneyError.unavailable
      }
      // Keep the one gesture inside the observed backdrop and away from the popover edge.
      let inset = bounds.insetBy(dx: 16, dy: 16)
      let candidates = [
        CGPoint(x: inset.maxX, y: inset.midY), CGPoint(x: inset.minX, y: inset.midY),
        CGPoint(x: inset.midX, y: inset.minY), CGPoint(x: inset.midX, y: inset.maxY),
      ]
      guard
        let point = candidates.first(where: {
          bounds.contains($0) && !popup.insetBy(dx: -8, dy: -8).contains($0)
        })
      else {
        capture(app, stage: "actions-dismissal-no-outside-point")
        XCTFail("No bounded point outside the observed Actions popover is available.")
        throw JourneyError.unavailable
      }
      let origin = app.coordinate(withNormalizedOffset: .zero)
      origin.withOffset(CGVector(dx: point.x - app.frame.minX, dy: point.y - app.frame.minY)).tap()
      XCTAssertTrue(region.waitForNonExistence(timeout: 5))
      XCTAssertEqual(app.popovers.count, 0)
      XCTAssertFalse(cancel.exists)
      XCTAssertFalse(app.sheets["Actions"].exists)
      return
    }
    // Action-sheet platforms retain their explicit native Cancel control and original guards.
    XCTAssertTrue(cancel.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "files.actions.cancel").count, 1)
    XCTAssertTrue(cancel.isEnabled)
    XCTAssertTrue(cancel.isHittable)
    cancel.tap()
    XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
    XCTAssertFalse(app.sheets["Actions"].exists)
  }

  @MainActor
  func testEmptyInventoryIsNotAnError() throws {
    let app = try launch("empty")
    defer { app.terminate() }
    let original = try open(app)
    let empty = app.staticTexts["file-versions.empty"]
    try reveal(empty, in: app.collectionViews["file-versions.list"], app: app)
    XCTAssertTrue(empty.waitForExistence(timeout: 10))
    XCTAssertEqual(
      empty.label, "No accessible version records were reported when this file was checked.")
    XCTAssertFalse(app.staticTexts["file-versions.error"].exists)
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
    try close(app, original: original)
  }

  @MainActor
  func testUnavailableHistoryIsNotEmptySuccess() throws {
    let app = try launch("unavailable")
    defer { app.terminate() }
    let original = try open(app)
    let error = app.staticTexts["file-versions.error"]
    try reveal(error, in: app.collectionViews["file-versions.list"], app: app)
    XCTAssertTrue(error.waitForExistence(timeout: 10))
    XCTAssertEqual(error.label, "Version history is unavailable for this file.")
    XCTAssertFalse(app.staticTexts["file-versions.empty"].exists)
    XCTAssertTrue(app.buttons["file-versions.refresh"].isEnabled)
    capture(app, stage: "unavailable-functional")
    try close(app, original: original)
  }

  @MainActor
  func testLoadingCancelRefreshCloseAndReopenDiscardState() throws {
    let app = try launch("loading")
    defer { app.terminate() }
    let original = try open(app)
    let cancel = app.buttons["file-versions.cancel"]
    try reveal(cancel, in: app.collectionViews["file-versions.list"], app: app)
    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["file-versions.refresh"].isEnabled)
    cancel.tap()
    XCTAssertTrue(app.staticTexts["file-versions.cancelled"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["file-versions.empty"].exists)
    app.buttons["file-versions.refresh"].tap()
    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
    try close(app, original: original)
    _ = try open(app)
    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["file-versions.cancelled"].exists)
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
    try close(app, original: original)
  }

  @MainActor
  func testSceneInactivityClearsAndDismissesHistory() throws {
    let app = try launch("populated")
    defer { app.terminate() }
    _ = try open(app)
    XCTAssertTrue(app.staticTexts["Version record 1"].waitForExistence(timeout: 10))
    XCUIDevice.shared.press(.home)
    app.activate()
    XCTAssertTrue(app.navigationBars["Personal"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["file-versions.close"].exists)
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
    _ = try open(app)
    XCTAssertTrue(app.staticTexts["file-versions.empty"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
  }

  @MainActor
  func testOrdinarySampleCannotLoadVersionMetadata() throws {
    let app = try launch(nil)
    defer { app.terminate() }
    let original = try open(app)
    let error = app.staticTexts["file-versions.error"]
    try reveal(error, in: app.collectionViews["file-versions.list"], app: app)
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertEqual(error.label, "These are sample files. Version history needs a connected server.")
    XCTAssertFalse(app.staticTexts["file-versions.empty"].exists)
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
    try close(app, original: original)
  }

  @MainActor
  func testPopulatedStrictAccessibility() throws {
    let app = try launch("populated")
    defer { app.terminate() }
    _ = try openUsingActions(app)
    try checkPopulated(app)
    capture(app, stage: "populated-audit")
    audit(app, stage: "populated")
  }

  @MainActor
  func testEmptyStrictAccessibility() throws {
    let app = try launch("empty")
    defer { app.terminate() }
    _ = try openUsingActions(app)
    let empty = app.staticTexts["file-versions.empty"]
    try reveal(empty, in: app.collectionViews["file-versions.list"], app: app)
    XCTAssertTrue(empty.exists)
    capture(app, stage: "empty-audit")
    audit(app, stage: "empty")
  }

  @MainActor
  private func launch(_ mode: String?) throws -> XCUIApplication {
    continueAfterFailure = false
    let theme = ProcessInfo.processInfo.environment["IOS_FILE_VERSIONS_TEST_THEME"] ?? "light"
    guard ["light", "dark"].contains(theme) else {
      XCTFail("The version-history theme must be exactly light or dark.")
      throw JourneyError.unavailable
    }
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", theme]
    if let mode { app.launchArguments += ["--ui-file-versions", mode] }
    app.launch()
    XCTAssertTrue(app.navigationBars["Personal"].waitForExistence(timeout: 10))
    return app
  }

  @MainActor
  private func open(_ app: XCUIApplication, grid: Bool = false) throws -> String {
    let item = app.buttons["files.item.project-plan"]
    try revealFile(item, app: app, grid: grid)
    let original = item.label
    if grid { capture(app, stage: "grid-context-before-primary-press") }
    item.press(forDuration: 0.7)
    let action = app.buttons["files.version-history"]
    XCTAssertTrue(action.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "files.version-history").count, 1)
    XCTAssertTrue(action.isEnabled)
    XCTAssertTrue(action.isHittable)
    action.tap()
    XCTAssertTrue(app.navigationBars["Version history"].waitForExistence(timeout: 5))
    capture(app, stage: "opened-before-close-guard")
    XCTAssertTrue(app.buttons["file-versions.close"].isHittable)
    return original
  }

  @MainActor
  private func requireGridMenuDismissed(_ app: XCUIApplication, stage: String) throws {
    // This is the menu entry. The files.view-history toolbar host remains visible.
    let entry = app.buttons.matching(identifier: "files.view-toggle")
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in entry.count == 0 }, object: nil)
    let state = XCTWaiter.wait(for: [dismissed], timeout: 5)
    guard state == .completed else {
      capture(app, stage: stage + "-menu-dismissal-failed")
      XCTFail("The View and history menu entry must disappear before grid input.")
      throw JourneyError.unavailable
    }
  }

  @MainActor
  private func openActionsDialog(_ app: XCUIApplication, grid: Bool = false) throws -> String {
    let item = app.buttons["files.item.project-plan"]
    try revealFile(item, app: app, grid: grid)
    let original = item.label
    let menu = app.buttons["files.actions.project-plan"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    XCTAssertEqual(menu.label, "Actions for Project plan.pdf")
    if grid { try revealFile(menu, app: app, grid: true, geometryOnly: true) }
    let nativeButtons = menu.descendants(matching: .button)
    let nativeCount = nativeButtons.count
    let nativeButton = nativeButtons.firstMatch
    capture(app, stage: "visible-actions-before-hittability")
    let tabs = app.tabBars.firstMatch
    let tabFrame = tabs.exists ? tabs.frame : .null
    let menuFrame = menu.frame
    let nativeFrame = nativeCount == 1 ? nativeButton.frame : .null
    let targetState = XCTAttachment(
      string: """
        Synthetic target: files.actions.project-plan
        Menu matches: \(app.buttons.matching(identifier: "files.actions.project-plan").count)
        Menu frame: \(menuFrame)
        Menu enabled: \(menu.isEnabled)
        Menu hittable: \(menu.isHittable)
        Native descendant Buttons: \(nativeCount)
        Native frame: \(nativeFrame)
        Native enabled: \(nativeCount == 1 && nativeButton.isEnabled)
        Native hittable: \(nativeCount == 1 && nativeButton.isHittable)
        Primary frame: \(item.frame)
        Navigation frame: \(app.navigationBars["Personal"].frame)
        Tab frame: \(tabFrame)
        App frame: \(app.frame)
        Sequential screenshot, hierarchy and target observations; capture can affect timing.
        """)
    targetState.name = "file-versions-visible-actions-before-hittability-target-state-synthetic"
    targetState.lifetime = .keepAlways
    add(targetState)
    // Interact with the identified Actions button; descendants are diagnostic only.
    XCTAssertEqual(app.buttons.matching(identifier: "files.actions.project-plan").count, 1)
    XCTAssertEqual(menu.identifier, "files.actions.project-plan")
    XCTAssertGreaterThanOrEqual(menuFrame.width, 44)
    XCTAssertGreaterThanOrEqual(menuFrame.height, 44)
    XCTAssertTrue(app.frame.contains(menuFrame))
    XCTAssertGreaterThanOrEqual(menuFrame.minY, app.navigationBars["Personal"].frame.maxY + 8)
    XCTAssertLessThanOrEqual(menuFrame.maxY, (tabFrame.isNull ? app.frame.maxY : tabFrame.minY) - 8)
    XCTAssertTrue(menu.isEnabled)
    guard menu.isHittable else {
      XCTFail("The identified Actions button must be hittable before input.")
      throw JourneyError.unavailable
    }
    menu.tap()
    capture(app, stage: "visible-actions-dialog-before-action-guard")
    return original
  }

  @MainActor
  private func openUsingActions(_ app: XCUIApplication, grid: Bool = false) throws -> String {
    let original = try openActionsDialog(app, grid: grid)
    let action = app.buttons["files.version-history"]
    XCTAssertTrue(action.waitForExistence(timeout: 5))
    XCTAssertTrue(action.isEnabled)
    XCTAssertTrue(action.isHittable)
    XCTAssertFalse(app.staticTexts["preview.error"].exists)
    capture(app, stage: "visible-actions-menu")
    action.tap()
    XCTAssertTrue(app.navigationBars["Version history"].waitForExistence(timeout: 5))
    capture(app, stage: "opened-before-close-guard")
    XCTAssertTrue(app.buttons["file-versions.close"].isHittable)
    return original
  }

  @MainActor
  private func checkPopulated(_ app: XCUIApplication) throws {
    let list = app.collectionViews["file-versions.list"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    for label in [
      "Project plan.pdf", "Alex Morgan", "Server: cloud.example.invalid", "Space: Personal",
    ] {
      XCTAssertTrue(list.staticTexts[label].exists)
    }
    for label in [
      "Version record 1", "Version record 2", "0 bytes", "Date unknown", "Size unknown",
    ] {
      let text = list.staticTexts[label].firstMatch
      try reveal(text, in: list, app: app)
      XCTAssertTrue(text.exists)
      XCTAssertEqual(text.label, label)
    }
    XCTAssertFalse(list.staticTexts["Version record 3"].exists)
    for action in ["Restore", "Download", "Preview", "Share", "Delete"] {
      XCTAssertFalse(list.buttons[action].exists)
    }
    XCTAssertFalse(app.staticTexts["file-versions.empty"].exists)
    XCTAssertFalse(app.staticTexts["file-versions.error"].exists)
  }

  @MainActor
  private func close(_ app: XCUIApplication, original: String, grid: Bool = false) throws {
    let close = app.buttons["file-versions.close"]
    XCTAssertTrue(close.isHittable)
    close.tap()
    XCTAssertTrue(close.waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.navigationBars["Personal"].exists)
    XCTAssertFalse(app.staticTexts["Version record 1"].exists)
    let file = app.buttons["files.item.project-plan"]
    try revealFile(file, app: app, grid: grid)
    XCTAssertEqual(file.label, original)
    XCTAssertTrue(file.isHittable)
  }

  @MainActor
  private func revealFile(
    _ item: XCUIElement, app: XCUIApplication, grid: Bool, geometryOnly: Bool = false
  ) throws {
    let surface = grid ? app.scrollViews["files.grid"] : app.collectionViews["files.list"]
    XCTAssertTrue(surface.waitForExistence(timeout: 5))
    for attempt in 0...6 {
      let screen = surface.frame.intersection(app.frame)
      let top = max(screen.minY, app.navigationBars["Personal"].frame.maxY) + 8
      let tabs = app.tabBars.firstMatch
      let bottom = (tabs.exists ? min(screen.maxY, tabs.frame.minY) : screen.maxY) - 8
      let usable = CGRect(x: screen.minX, y: top, width: screen.width, height: max(0, bottom - top))
      if item.exists && (geometryOnly || item.isHittable) && usable.contains(item.frame) { return }
      guard attempt < 6, surface.exists else { break }
      if item.exists && item.frame.midY < usable.midY {
        surface.swipeDown()
      } else {
        surface.swipeUp()
      }
    }
    capture(app, stage: "source-unavailable")
    XCTFail("The source file must remain reachable in the native Files surface.")
    throw JourneyError.unavailable
  }

  @MainActor
  private func reveal(
    _ text: XCUIElement, in list: XCUIElement, app: XCUIApplication, edge: ParagraphEdge? = nil
  ) throws {
    for attempt in 0...6 {
      let top = max(list.frame.minY, app.navigationBars["Version history"].frame.maxY) + 8
      let bottom = min(list.frame.maxY, app.buttons["file-versions.close"].frame.minY) - 8
      let usable = CGRect(
        x: list.frame.minX, y: top, width: list.frame.width, height: max(0, bottom - top))
      if !text.exists {
        guard attempt < 6, usable.height > 40 else { break }
        list.swipeUp()
        continue
      }
      if edge == nil && text.exists && text.frame.height > usable.height && usable.height > 40 {
        try reveal(text, in: list, app: app, edge: .top)
        capture(app, stage: "long-metadata-top")
        try reveal(text, in: list, app: app, edge: .bottom)
        capture(app, stage: "long-metadata-bottom")
        return
      }
      let frame = text.frame
      let horizontal = frame.minX >= usable.minX && frame.maxX <= usable.maxX
      let visible: Bool
      switch edge {
      case .top: visible = frame.minY >= usable.minY && frame.minY <= usable.midY
      case .bottom: visible = frame.maxY <= usable.maxY && frame.maxY >= usable.midY
      case nil: visible = usable.contains(frame)
      }
      if text.exists && horizontal && visible && text.isHittable { return }
      guard attempt < 6, usable.height > 40, text.exists else { break }
      let down =
        edge == .top
        ? frame.minY < usable.minY
        : edge == .bottom ? frame.maxY < usable.maxY : frame.midY < usable.midY
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let distance = usable.height * 0.4
      let start = origin.withOffset(
        CGVector(dx: usable.midX, dy: usable.midY + (down ? -distance / 2 : distance / 2)))
      let end = origin.withOffset(
        CGVector(dx: usable.midX, dy: usable.midY + (down ? distance / 2 : -distance / 2)))
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: "metadata-unavailable")
    XCTFail("The full metadata or control must be reachable above Close.")
    throw JourneyError.unavailable
  }

  private enum JourneyError: Error { case unavailable }
  private enum ParagraphEdge: Equatable { case top, bottom }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    let provenance = XCTAttachment(
      string: """
        Version history synthetic stage: \(stage)
        Arguments: \(app.launchArguments.joined(separator: " "))
        Real metadata client/parser over fixed Graph/DAV responses; no sockets, stored credentials or revision content.
        Source/runtime/theme/text category require runner provenance and native capture review.
        """)
    provenance.name = "file-versions-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "file-versions-\(stage)-native-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "file-versions-\(stage)-hierarchy-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  private func audit(_ app: XCUIApplication, stage: String) {
    let previous = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previous }
    var capturedIssue = false
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        var element = "No issue element"
        if let target = issue.element {
          do {
            let snapshot = try target.snapshot()
            element =
              "Identifier: \(snapshot.identifier)\nLabel: \(snapshot.label)\nFrame: \(snapshot.frame)"
          } catch { element = "Snapshot failed (\(String(reflecting: type(of: error))))" }
        }
        let attachment = XCTAttachment(
          string: """
            Synthetic version history: \(stage)
            Type: \(issue.auditType)
            Summary: \(issue.compactDescription)
            Details: \(issue.detailedDescription)
            \(element)
            """)
        attachment.name = "file-versions-\(stage)-strict-accessibility-issue"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        if !capturedIssue {
          capturedIssue = true
          self.capture(app, stage: stage + "-accessibility-issue")
        }
        return false
      }
    } catch { XCTFail("The strict version-history accessibility audit failed at \(stage).") }
  }
}
