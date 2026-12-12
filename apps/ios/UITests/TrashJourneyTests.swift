import CoreGraphics
import Foundation
import XCTest

/// Real native views and TrashClient parsers over fixed in-memory Graph/DAV responses.
final class TrashJourneyTests: XCTestCase {
  private let longName = "研究資料 — [Quarterly review](notes) & planning records 2026.txt"
  private var longPath: String {
    "/Documents/Team research/日本語/Quarterly planning records/" + longName
  }
  @MainActor
  func testDeletedFilesListRefreshAndCloseAreReadOnly() throws {
    continueAfterFailure = false
    let app = try launch("populated")
    defer { app.terminate() }
    try open(app, useFolderToolbar: true)
    let list = app.collectionViews["trash.list"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    for scope in ["Alex Morgan", "Server: cloud.example.invalid", "Space: Personal"] {
      XCTAssertTrue(list.staticTexts[scope].exists)
    }
    let report = list.staticTexts[longName].firstMatch
    try reveal(report, in: list, app: app)
    try reveal(list.staticTexts["Encryption status unknown"].firstMatch, in: list, app: app)
    try reveal(list.staticTexts["Encrypted item"].firstMatch, in: list, app: app)
    XCTAssertFalse(app.buttons["Restore"].exists)
    XCTAssertFalse(app.buttons["Delete permanently"].exists)
    capture(app, stage: "populated")
    try exposeAccountForAudit(in: list, navigationTitle: "Deleted files", app: app)
    audit(app, stage: "populated")
    app.buttons["trash.refresh"].tap()
    // This observes the rendered row again, not proof of a new network request.
    try reveal(report, in: list, app: app, towardsTop: true)
    let row = list.buttons.containing(.staticText, identifier: longName).firstMatch
    XCTAssertTrue(row.isHittable)
    try closeAndCheckFiles(app)
  }

  @MainActor
  func testDeletedFileLiteralDetailsAndCloseAreReadOnly() throws {
    continueAfterFailure = false
    let app = try launch("populated")
    defer { app.terminate() }
    try open(app)
    let list = app.collectionViews["trash.list"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    let report = list.staticTexts[longName].firstMatch
    try reveal(report, in: list, app: app)
    let row = list.buttons.containing(.staticText, identifier: longName).firstMatch
    XCTAssertTrue(row.isHittable)
    row.tap()
    XCTAssertTrue(app.navigationBars["Deleted item"].waitForExistence(timeout: 5))
    let details = app.scrollViews["trash.details"]
    XCTAssertTrue(details.waitForExistence(timeout: 5))
    // The viewport is unchanged until a drag. Avoid repeating six remote AX queries
    // for each field on a stationary screen, especially on the SE.
    var viewport = detailViewport(details, app: app)
    var visibleText = try detailTextFrames(details)
    for value in [
      "Alex Morgan", "Server: cloud.example.invalid", "Personal", longName, longPath,
      "Size unknown", "Deletion time unknown", "Encryption status unknown",
    ] {
      let text = details.staticTexts[value].firstMatch
      if let frame = visibleText[value], viewport.contains(frame), text.isHittable {
        XCTAssertEqual(text.label, value, "The detail must expose the complete literal metadata.")
        continue
      }
      try revealDetailValue(text, in: details, app: app)
      XCTAssertEqual(text.label, value, "The detail must expose the complete literal metadata.")
      viewport = detailViewport(details, app: app)
      visibleText = try detailTextFrames(details)
    }
    XCTAssertFalse(app.buttons["Restore"].exists)
    XCTAssertFalse(app.buttons["Download"].exists)
    capture(app, stage: "literal-details")
    try exposeAccountForAudit(in: details, navigationTitle: "Deleted item", app: app)
    audit(app, stage: "literal-details")
    try closeAndCheckFiles(app)
  }

  @MainActor
  func testDeletedFilesEmptyIsSuccessfulInventoryAndKeepsCloseAvailable() throws {
    continueAfterFailure = false
    let app = try launch("empty")
    defer { app.terminate() }
    try open(app)
    XCTAssertTrue(app.staticTexts["trash.empty"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["trash.error"].exists)
    capture(app, stage: "empty")
    audit(app, stage: "empty")
    try closeAndCheckFiles(app)
  }

  @MainActor
  func testDeletedFilesUsesTheSelectedMenuAppearance() throws {
    continueAfterFailure = false
    let opaque = try emptyCanvasRed(menuAppearance: "opaque")
    let clear = try emptyCanvasRed(menuAppearance: "clear")
    XCTAssertGreaterThan(
      abs(opaque - clear), 5, "Menu appearance must change the Deleted files canvas.")
  }

  @MainActor
  func testDeletedFilesUnsupportedIsNotAnEmptySuccess() throws {
    continueAfterFailure = false
    let app = try launch("unsupported")
    defer { app.terminate() }
    try open(app)
    let failure = app.staticTexts["trash.error"]
    XCTAssertTrue(failure.waitForExistence(timeout: 10))
    XCTAssertEqual(failure.label, "This Space does not provide a deleted-file inventory.")
    XCTAssertFalse(app.staticTexts["trash.empty"].exists)
    XCTAssertTrue(app.buttons["trash.refresh"].isEnabled)
    capture(app, stage: "unsupported")
    audit(app, stage: "unsupported")
    try closeAndCheckFiles(app)
  }

  @MainActor
  func testDeletedFilesLoadingCancelCloseAndReopenDiscardState() throws {
    continueAfterFailure = false
    let app = try launch("loading")
    defer { app.terminate() }
    try open(app)
    let cancel = app.buttons["trash.cancel"]
    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["trash.close"].isHittable)
    cancel.tap()
    XCTAssertTrue(app.staticTexts["trash.cancelled"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["trash.empty"].exists)
    capture(app, stage: "cancelled")
    app.buttons["trash.refresh"].tap()
    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
    try closeAndCheckFiles(app)
    try open(app)
    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["trash.cancelled"].exists)
    capture(app, stage: "reopened-loading")
    audit(app, stage: "reopened-loading")
    try closeAndCheckFiles(app)
  }

  @MainActor
  func testDeletedFilesByteDistinctUnicodeRowsAreBothPresented() throws {
    continueAfterFailure = false
    let app = try launch("unicode")
    defer { app.terminate() }
    try open(app)
    XCTAssertTrue(app.staticTexts["Unicode identity.txt"].firstMatch.waitForExistence(timeout: 10))
    XCTAssertEqual(app.staticTexts.matching(identifier: "Unicode identity.txt").count, 2)
    capture(app, stage: "byte-distinct-unicode-rows")
    audit(app, stage: "byte-distinct-unicode-rows")
    try closeAndCheckFiles(app)
  }

  @MainActor
  private func launch(_ mode: String, menuAppearance: String? = nil) throws -> XCUIApplication {
    let theme = ProcessInfo.processInfo.environment["IOS_TRASH_TEST_THEME"] ?? "light"
    guard ["light", "dark"].contains(theme) else {
      XCTFail("IOS_TRASH_TEST_THEME must be exactly light or dark.")
      throw LaunchError.invalidTheme
    }
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", theme, "--ui-trash-inventory", mode]
    // Keep the default inventory deterministic even after an interrupted Glass journey.
    app.launchArguments += [
      "-topBarAppearance", "opaque", "-compactDockAppearance", "opaque",
      "-menuAppearance", menuAppearance ?? "opaque",
    ]
    app.launch()
    return app
  }

  @MainActor
  private func emptyCanvasRed(menuAppearance: String) throws -> Int {
    let app = try launch("empty", menuAppearance: menuAppearance)
    defer { app.terminate() }
    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Personal", in: app, timeout: 10))
    try XCTSkipUnless(
      FilesBrowserChrome.isCompact(in: app),
      "The bundled menu background is available in compact layouts.")
    try open(app)
    XCTAssertTrue(app.staticTexts["trash.empty"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["trash.batch-select"].exists)
    let screenshot = capture(app, stage: "menu-appearance-\(menuAppearance)")
    let image = try XCTUnwrap(screenshot.image.cgImage)
    // Compare the empty canvas below the inventory and above the Close footer.
    let region = CGRect(
      x: CGFloat(image.width) * 0.2, y: CGFloat(image.height) * 0.68,
      width: CGFloat(image.width) * 0.6, height: CGFloat(image.height) * 0.14
    ).integral
    let sample = try XCTUnwrap(image.cropping(to: region))
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
          | CGImageAlphaInfo.premultipliedLast.rawValue))
    context.interpolationQuality = .high
    context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixels = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
    return Int(pixels.pointee)
  }

  @MainActor
  private func open(_ app: XCUIApplication, useFolderToolbar: Bool = false) throws {
    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Personal", in: app, timeout: 10))
    let compact = FilesBrowserChrome.isCompact(in: app)
    if !useFolderToolbar, compact {
      try NavigationJourney.open("deleted-files", in: app)
    } else {
      let menu = app.buttons["files.view-history"]
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      XCTAssertTrue(menu.isHittable)
      menu.tap()
      let deleted = app.buttons["files.deleted-files"]
      XCTAssertTrue(deleted.waitForExistence(timeout: 5))
      let panel = app.scrollViews["files.view-history.actions"]
      for _ in 0..<3 where !deleted.isHittable && panel.exists { panel.swipeUp() }
      XCTAssertTrue(deleted.isHittable)
      XCTAssertTrue(deleted.isEnabled)
      deleted.tap()
    }
    let opened = app.navigationBars["Deleted files"].waitForExistence(timeout: 5)
    capture(app, stage: opened ? "opened-before-close-guard" : "opening-failed")
    XCTAssertTrue(opened)
    XCTAssertFalse(app.staticTexts["Opening Raiun"].exists)
    if compact {
      XCTAssertFalse(FilesBrowserChrome.isCompact(in: app), "The covered dock must be absent.")
      XCTAssertFalse(app.buttons["navigation.menu"].exists)
    }
    XCTAssertTrue(app.buttons["trash.close"].isHittable)
  }

  @MainActor
  private func closeAndCheckFiles(_ app: XCUIApplication) throws {
    let close = app.buttons["trash.close"]
    XCTAssertTrue(close.isHittable)
    close.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: close)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    XCTAssertFalse(app.navigationBars["Deleted item"].exists)
    capture(app, stage: "files-before-integrity-scroll")
    let documents = app.buttons["files.item.documents"]
    try revealFile(documents, app: app, towardsTop: true, stage: "documents")
    XCTAssertTrue(documents.exists)
    XCTAssertTrue(documents.isHittable)
    capture(app, stage: "files-documents-unchanged")
    let project = app.buttons["files.item.project-plan"]
    try revealFile(project, app: app, towardsTop: false, stage: "project-plan")
    XCTAssertTrue(project.exists)
    XCTAssertTrue(project.isHittable)
    capture(app, stage: "files-unchanged")
  }

  @MainActor
  private func revealFile(
    _ file: XCUIElement, app: XCUIApplication, towardsTop: Bool, stage: String
  ) throws {
    let list = app.collectionViews["files.list"]
    XCTAssertTrue(list.exists)
    let upperChrome = try XCTUnwrap(FilesBrowserChrome.upperFrame(in: app))
    let bottomBar = NavigationObstructions.bottomFrame(in: app)
    XCTAssertTrue(
      !bottomBar.isNull || app.descendants(matching: .any)["navigation.personal"].exists)
    for attempt in 0...6 {
      let screen = list.frame.intersection(app.frame)
      let top = max(screen.minY, upperChrome.maxY) + 8
      let bottom = (bottomBar.isNull ? screen.maxY : min(screen.maxY, bottomBar.minY)) - 8
      let usable = CGRect(
        x: screen.minX, y: top, width: screen.width, height: max(0, bottom - top))
      guard usable.height > 40 else { break }
      if file.exists && file.isHittable && file.frame.intersects(usable) { return }
      guard attempt < 6 else { break }
      let down = file.exists ? file.frame.midY < usable.midY : towardsTop
      let distance = usable.height * 0.4
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let start = origin.withOffset(
        CGVector(
          dx: usable.midX - app.frame.minX,
          dy: usable.midY - app.frame.minY + (down ? -distance / 2 : distance / 2)))
      let end = origin.withOffset(
        CGVector(
          dx: usable.midX - app.frame.minX,
          dy: usable.midY - app.frame.minY + (down ? distance / 2 : -distance / 2)))
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: "files-" + stage + "-unavailable")
    XCTFail("The checked file must remain reachable after Close: " + stage)
    throw DetailError.unavailable
  }

  @MainActor
  private func reveal(
    _ element: XCUIElement, in scroll: XCUIElement, app: XCUIApplication,
    towardsTop: Bool = false
  ) throws {
    for attempt in 0...6 {
      let navigation =
        app.navigationBars["Deleted item"].exists
        ? app.navigationBars["Deleted item"] : app.navigationBars["Deleted files"]
      let top = max(scroll.frame.minY, navigation.frame.maxY) + 8
      let bottom = min(scroll.frame.maxY, app.buttons["trash.close"].frame.minY) - 8
      let usable = CGRect(
        x: scroll.frame.minX, y: top, width: scroll.frame.width, height: max(0, bottom - top))
      guard usable.height > 40 else { break }
      if element.exists && element.isHittable && element.frame.intersects(usable) { return }
      guard attempt < 6 else { break }
      let down = element.exists ? element.frame.midY < usable.midY : towardsTop
      let distance = usable.height * 0.4
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let start = origin.withOffset(
        CGVector(
          dx: usable.midX - app.frame.minX,
          dy: usable.midY - app.frame.minY + (down ? -distance / 2 : distance / 2)))
      let end = origin.withOffset(
        CGVector(
          dx: usable.midX - app.frame.minX,
          dy: usable.midY - app.frame.minY + (down ? distance / 2 : -distance / 2)))
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: "metadata-unavailable")
    XCTFail("The literal metadata value must be reachable in its native scroll surface.")
    throw DetailError.unavailable
  }
  @MainActor
  private func revealDetailValue(
    _ element: XCUIElement, in scroll: XCUIElement, app: XCUIApplication
  ) throws {
    if !element.exists { try reveal(element, in: scroll, app: app) }
    let usable = detailViewport(scroll, app: app)
    if element.frame.height <= usable.height {
      try reachDetailEdge(element, in: scroll, app: app, edge: .entire)
      return
    }
    // A tall paragraph is not simultaneously visible. Observe both ends in
    // separate native captures; the full AX label remains an independent check.
    try reachDetailEdge(element, in: scroll, app: app, edge: .top)
    capture(app, stage: "long-literal-top")
    try reachDetailEdge(element, in: scroll, app: app, edge: .bottom)
    capture(app, stage: "long-literal-bottom")
  }

  private enum DetailEdge { case entire, top, bottom }

  @MainActor
  private func reachDetailEdge(
    _ element: XCUIElement, in scroll: XCUIElement, app: XCUIApplication, edge: DetailEdge
  ) throws {
    for attempt in 0...6 {
      let usable = detailViewport(scroll, app: app)
      guard usable.height > 40, element.exists else { break }
      let frame = element.frame
      let horizontal = frame.minX >= usable.minX && frame.maxX <= usable.maxX
      let visible: Bool
      let delta: CGFloat
      switch edge {
      case .entire:
        visible = usable.contains(frame)
        delta = frame.minY < usable.minY ? frame.minY - usable.minY : frame.maxY - usable.maxY
      case .top:
        visible = frame.minY >= usable.minY && frame.minY <= usable.minY + usable.height / 4
        delta = frame.minY - usable.minY
      case .bottom:
        visible = frame.maxY <= usable.maxY && frame.maxY >= usable.maxY - usable.height / 4
        delta = frame.maxY - usable.maxY
      }
      if horizontal && visible && element.isHittable { return }
      guard horizontal, attempt < 6 else { break }
      let distance = min(usable.height * 0.4, max(1, abs(delta)))
      let down = delta < 0
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let start = origin.withOffset(
        CGVector(
          dx: usable.midX - app.frame.minX,
          dy: usable.midY - app.frame.minY + (down ? -distance / 2 : distance / 2)))
      let end = origin.withOffset(
        CGVector(
          dx: usable.midX - app.frame.minX,
          dy: usable.midY - app.frame.minY + (down ? distance / 2 : -distance / 2)))
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: "literal-detail-edge-unavailable")
    XCTFail("The complete value or the requested paragraph edge must be visible above Close.")
    throw DetailError.unavailable
  }

  @MainActor
  private func detailTextFrames(_ details: XCUIElement) throws -> [String: CGRect] {
    let snapshot = try details.snapshot()
    var nodes = snapshot.children
    var frames = [String: CGRect]()
    while let node = nodes.popLast() {
      if node.elementType == .staticText { frames[node.label] = node.frame }
      nodes.append(contentsOf: node.children)
    }
    return frames
  }

  @MainActor
  private func detailViewport(_ scroll: XCUIElement, app: XCUIApplication) -> CGRect {
    let frame = scroll.frame
    let top = max(frame.minY, app.navigationBars["Deleted item"].frame.maxY) + 8
    let bottom = min(frame.maxY, app.buttons["trash.close"].frame.minY) - 8
    return CGRect(x: frame.minX, y: top, width: frame.width, height: max(0, bottom - top))
  }

  private enum DetailError: Error { case unavailable }
  private enum LaunchError: Error { case invalidTheme }

  /// A scrolled label can be behind the navigation bar yet still in the AX tree.
  /// Check the lower values first, then audit the complete account block at rest.
  @MainActor
  private func exposeAccountForAudit(
    in scroll: XCUIElement, navigationTitle: String, app: XCUIApplication
  ) throws {
    let name = scroll.staticTexts["Alex Morgan"].firstMatch
    let title = app.navigationBars[navigationTitle]
    let top = title.frame.maxY
    if !name.exists || name.frame.minY < top || !name.isHittable {
      scroll.swipeDown()
    }
    let viewport = CGRect(
      x: scroll.frame.minX, y: top, width: scroll.frame.width,
      height: app.buttons["trash.close"].frame.minY - top)
    let labels =
      navigationTitle == "Deleted item"
      ? ["Account", "Alex Morgan", "Server", "Server: cloud.example.invalid", "Personal"]
      : ["Alex Morgan", "Server: cloud.example.invalid", "Space: Personal"]
    for label in labels {
      let field = scroll.staticTexts[label].firstMatch
      XCTAssertTrue(field.exists || field.waitForExistence(timeout: 5))
      XCTAssertTrue(viewport.contains(field.frame) && field.isHittable, label)
    }
    capture(app, stage: "audit-" + navigationTitle)
  }

  @MainActor
  @discardableResult
  private func capture(_ app: XCUIApplication, stage: String) -> XCUIScreenshot {
    let themeIndex = app.launchArguments.firstIndex(of: "--ui-theme")
    let theme = themeIndex.map { app.launchArguments[$0 + 1] } ?? "unavailable"
    let menuIndex = app.launchArguments.firstIndex(of: "-menuAppearance")
    let menu = menuIndex.map { app.launchArguments[$0 + 1] } ?? "default"
    let provenance = XCTAttachment(
      string: """
        Paired Debug deleted-file inventory fixture: \(stage).
        Requested theme: \(theme); actual appearance requires native screenshot review.
        Requested menu appearance: \(menu).
        App Dynamic Type category is not exposed by this XCTest process; use helper Simulator observations.
        Real parsers; no sockets, saved credentials, restore or delete.
        """)
    provenance.name = "trash-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let image = app.screenshot()
    let screenshot = XCTAttachment(screenshot: image)
    screenshot.name = "trash-\(stage)-native-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "trash-\(stage)-hierarchy-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
    return image
  }

  @MainActor
  private func audit(_ app: XCUIApplication, stage: String) {
    let previous = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previous }
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        let element = issue.element
        let attachment = XCTAttachment(
          string: """
            Synthetic deleted-file inventory: \(stage)
            Type: \(issue.auditType)
            Summary: \(issue.compactDescription)
            Details: \(issue.detailedDescription)
            Element: \(element?.identifier ?? "none")
            Label: \(element?.label ?? "none")
            Frame: \(String(describing: element?.frame))
            """)
        attachment.name = "trash-\(stage)-strict-accessibility-issue"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        return false
      }
    } catch {
      XCTFail("The strict deleted-file inventory audit failed at \(stage).")
    }
  }
}
