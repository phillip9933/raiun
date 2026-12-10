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

/// Uses the explicit Files menu, never the platform's implicit toolbar overflow.
enum FilesToolbarNavigation {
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

/// Routes through the visible dock/sidebar or, for an unpinned item, the Menu sheet.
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
    guard item.waitForExistence(timeout: 5), item.isHittable else {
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
