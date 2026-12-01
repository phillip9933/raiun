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
    let cancel = app.buttons["files.actions.cancel"]
    XCTAssertTrue(cancel.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "files.actions.cancel").count, 1)
    XCTAssertTrue(cancel.isEnabled)
    XCTAssertTrue(cancel.isHittable)
    cancel.tap()
    XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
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
  func testObserveActionsInListAndGridWithoutOpeningMenu() throws {
    let app = try launch("populated", hitOwner: true)
    defer { app.terminate() }
    let item = app.buttons["files.item.project-plan"]
    try revealFile(item, app: app, grid: false)
    try observeActions(app, grid: false)
    try FilesToolbarNavigation.openViewAndHistory(in: app)
    let grid = app.buttons["Grid view"]
    XCTAssertTrue(grid.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "files.view-toggle").count, 1)
    XCTAssertTrue(grid.isEnabled)
    XCTAssertTrue(grid.isHittable)
    grid.tap()
    try requireGridMenuDismissed(app, stage: "grid-observation")
    try revealFile(item, app: app, grid: true)
    try observeActions(app, grid: true)
  }

  @MainActor
  private func launch(_ mode: String?, hitOwner: Bool = false) throws -> XCUIApplication {
    continueAfterFailure = false
    let theme = ProcessInfo.processInfo.environment["IOS_FILE_VERSIONS_TEST_THEME"] ?? "light"
    guard ["light", "dark"].contains(theme) else {
      XCTFail("The version-history theme must be exactly light or dark.")
      throw JourneyError.unavailable
    }
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", theme]
    if let mode { app.launchArguments += ["--ui-file-versions", mode] }
    if hitOwner { app.launchArguments += ["--ui-file-versions-hit-owner"] }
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
  private func observeActions(_ app: XCUIApplication, grid: Bool) throws {
    let layout = grid ? "grid" : "list"
    let stage = "actions-layout-" + layout
    let surface = grid ? app.scrollViews["files.grid"] : app.collectionViews["files.list"]
    let matches = app.buttons.matching(identifier: "files.actions.project-plan")
    let outerCount = matches.count
    var observation: [String: Any] = [
      "schema": 1, "synthetic": true, "layout": layout, "outerCount": outerCount,
      "outerIdentifier": NSNull(), "outerFrame": NSNull(), "viewport": NSNull(),
      "outerEnabled": NSNull(), "outerHittable": NSNull(), "finiteGeometry": false,
      "childRepresentation": "unavailable", "childCount": NSNull(),
      "childIdentifier": NSNull(), "childFrame": NSNull(),
      "childEnabled": NSNull(), "childHittable": NSNull(),
    ]
    guard outerCount == 1 else {
      capture(app, stage: stage)
      try recordActionsObservation(observation, stage: stage)
      XCTFail("The observed Actions element must be unique.")
      throw JourneyError.unavailable
    }
    let menu = matches.element
    var viewport = CGRect.null
    for attempt in 0...6 {
      let screen = surface.frame.intersection(app.frame)
      let top = max(screen.minY, app.navigationBars["Personal"].frame.maxY) + 8
      let tabs = app.tabBars.firstMatch
      let bottom = (tabs.exists ? min(screen.maxY, tabs.frame.minY) : screen.maxY) - 8
      viewport = CGRect(
        x: screen.minX, y: top, width: screen.width, height: max(0, bottom - top))
      let frame = menu.frame
      guard
        [viewport, frame].flatMap({ [$0.minX, $0.minY, $0.width, $0.height] })
          .allSatisfy(\.isFinite), !viewport.isEmpty, !frame.isEmpty
      else { break }
      if viewport.contains(frame) { break }
      guard attempt < 6 else { break }
      // Move only for offscreen geometry, never in response to observed hittability.
      if frame.midY < viewport.midY { surface.swipeDown() } else { surface.swipeUp() }
    }
    capture(app, stage: stage)
    let children = menu.descendants(matching: .button)
    let childCount = children.count
    let child: XCUIElement? = childCount == 1 ? children.element : nil
    let outerFrame = menu.frame
    let childFrame = child?.frame
    let frames = [viewport, outerFrame] + (childFrame.map { [$0] } ?? [])
    let finite = frames.flatMap { [$0.minX, $0.minY, $0.width, $0.height] }
      .allSatisfy(\.isFinite)
    func coordinates(_ frame: CGRect) -> Any {
      let values = [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) }
      if values.allSatisfy(\.isFinite) { return values }
      return NSNull()
    }
    observation["outerIdentifier"] = menu.identifier
    observation["outerFrame"] = coordinates(outerFrame)
    observation["viewport"] = coordinates(viewport)
    observation["outerEnabled"] = menu.isEnabled
    observation["outerHittable"] = menu.isHittable
    observation["finiteGeometry"] = finite
    observation["childCount"] = childCount
    observation["childRepresentation"] =
      childCount == 0 ? "leaf" : childCount == 1 ? "unique-child" : "ambiguous"
    if let child, let childFrame {
      observation["childIdentifier"] = child.identifier
      observation["childFrame"] = coordinates(childFrame)
      observation["childEnabled"] = child.isEnabled
      observation["childHittable"] = child.isHittable
    }
    try recordActionsObservation(observation, stage: stage)
    XCTAssertEqual(matches.count, 1)
    XCTAssertEqual(menu.identifier, "files.actions.project-plan")
    XCTAssertEqual(menu.label, "Actions for Project plan.pdf")
    XCTAssertTrue(finite)
    XCTAssertFalse(viewport.isEmpty)
    for frame in [outerFrame] + (childFrame.map { [$0] } ?? []) {
      XCTAssertGreaterThanOrEqual(frame.width, 44)
      XCTAssertGreaterThanOrEqual(frame.height, 44)
      XCTAssertTrue(viewport.contains(frame))
    }
    guard childCount <= 1 else {
      XCTFail("The observed Actions descendants are ambiguous; no child was selected.")
      throw JourneyError.unavailable
    }
    // These bits are observations. Required interaction/audit journeys remain separate.
  }

  @MainActor
  private func recordActionsObservation(_ observation: [String: Any], stage: String) throws {
    let data = try JSONSerialization.data(withJSONObject: observation, options: [.sortedKeys])
    let attachment = XCTAttachment(string: String(decoding: data, as: UTF8.self))
    attachment.name = "file-versions-" + stage + "-target-state-synthetic"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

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
