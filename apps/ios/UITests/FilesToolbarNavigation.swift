import CoreGraphics
import XCTest

enum NavigationObstructions {
  @MainActor
  static func bottomFrame(in app: XCUIApplication) -> CGRect {
    let dock = app.descendants(matching: .any)["navigation.dock"]
    if dock.exists && !dock.frame.isEmpty { return dock.frame }
    let tabBar = app.tabBars.firstMatch
    return tabBar.exists ? tabBar.frame : .null
  }
}

enum FilesReachability {
  @MainActor
  static func reveal(
    _ file: XCUIElement, in list: XCUIElement, app: XCUIApplication,
    above bottomControl: XCUIElement? = nil
  ) -> Bool {
    for attempt in 0...3 {
      guard list.exists else { return false }
      let screen = app.frame
      let listFrame = list.frame.intersection(screen)
      let navigation = app.navigationBars.firstMatch
      let top = navigation.exists ? max(listFrame.minY, navigation.frame.maxY) : listFrame.minY
      let bottomBar = NavigationObstructions.bottomFrame(in: app)
      var bottom = bottomBar.isNull ? listFrame.maxY : min(listFrame.maxY, bottomBar.minY)
      if let bottomControl, bottomControl.exists { bottom = min(bottom, bottomControl.frame.minY) }
      guard bottom - top > 44 else { return false }
      let visible = CGRect(x: listFrame.minX, y: top, width: listFrame.width, height: bottom - top)
      let row = file.exists ? file.frame : .null
      if !row.isNull, visible.contains(row), file.isHittable { return true }
      guard attempt < 3 else { return false }

      // Begin and end inside the visible list, above the dock and transfer card.
      let towardTop = !row.isNull && row.minY < top
      let movement = towardTop ? visible.height * 0.4 : -visible.height * 0.4
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let start = origin.withOffset(
        CGVector(dx: visible.midX - screen.minX, dy: visible.midY - screen.minY))
      start.press(
        forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: movement)),
        withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    return false
  }
}

/// Uses the explicit Files menu, never the platform's implicit toolbar overflow.
enum FilesToolbarNavigation {
  @MainActor
  static func openFolderSearch(in app: XCUIApplication) throws -> XCUIElement {
    enum NavigationError: Error { case unavailable }
    let field = app.textFields["files.search"]
    if !field.exists {
      let search = app.buttons["files.search.toggle"]
      guard search.waitForExistence(timeout: 5), search.isHittable else {
        XCTFail("Files must expose the folder search control.")
        throw NavigationError.unavailable
      }
      search.tap()
    }
    guard field.waitForExistence(timeout: 5), field.isHittable else {
      XCTFail("The folder search field must be hittable after opening it.")
      throw NavigationError.unavailable
    }
    return field
  }

  @MainActor
  static func folderSearchValue(in app: XCUIApplication) -> String? {
    let field = app.textFields["files.search"]
    return field.exists ? field.value as? String : nil
  }

  @MainActor
  static func openViewAndHistory(in app: XCUIApplication) throws {
    enum NavigationError: Error { case unavailable }
    let menu = app.buttons["files.view-history"]
    guard menu.waitForExistence(timeout: 5), menu.isHittable else {
      XCTFail("Files must expose its View and history menu directly.")
      throw NavigationError.unavailable
    }
    XCTAssertTrue(app.buttons["files.search-account"].isHittable)
    XCTAssertTrue(app.buttons["files.add"].exists)
    menu.tap()
  }
}

/// Routes through the visible dock/sidebar or the leading drawer.
enum NavigationJourney {
  private enum Unavailable: Error { case missing, ambiguous }

  @MainActor
  static func requirePinned(_ key: String, in app: XCUIApplication) throws {
    let matches = app.descendants(matching: .any).matching(identifier: "navigation.\(key)")
    guard matches.firstMatch.waitForExistence(timeout: 10),
      try visibleControl(in: matches) != nil
    else {
      XCTFail("No visible pinned destination for \(key).")
      throw Unavailable.missing
    }
  }

  @MainActor
  static func open(_ key: String, in app: XCUIApplication) throws {
    let direct = app.descendants(matching: .any).matching(identifier: "navigation.\(key)")
    let menu = app.buttons["navigation.menu"]
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in direct.firstMatch.exists || menu.exists }, object: nil)
    guard XCTWaiter.wait(for: [ready], timeout: 10) == .completed else {
      XCTFail("Neither the destination nor the navigation menu appeared.")
      throw Unavailable.missing
    }
    if let button = try visibleControl(in: direct) {
      button.tap()
      return
    }
    guard menu.exists, menu.isHittable else {
      XCTFail("The navigation menu must be hittable.")
      throw Unavailable.missing
    }
    menu.tap()
    let id = key == "settings" ? "navigation.settings" : "navigation.menu.\(key)"
    let item = app.buttons[id]
    let drawer = app.scrollViews["navigation.drawer.items"]
    let exists = item.waitForExistence(timeout: 5)
    if exists, drawer.exists {
      for _ in 0..<3 where !item.isHittable { drawer.swipeUp() }
    }
    guard exists, item.isHittable else {
      XCTFail("The menu did not expose a hittable destination for \(key).")
      throw Unavailable.missing
    }
    item.tap()
  }

  @MainActor
  private static func visibleControl(in matches: XCUIElementQuery) throws -> XCUIElement? {
    let hittable = matches.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    guard let control = hittable.last else { return nil }
    guard hittable.allSatisfy({ $0.frame == control.frame }) else {
      XCTFail("Distinct navigation controls share one identifier.")
      throw Unavailable.ambiguous
    }
    return control
  }
}
