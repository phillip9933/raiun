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

/// Opens Settings through a visible native tab/sidebar or the explicit navigation menu.
enum SettingsNavigation {
  @MainActor
  static func open(in app: XCUIApplication) throws {
    enum NavigationError: Error { case unavailable, ambiguous }
    let query = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ OR (elementType == %d AND label == %@)",
        "navigation.settings", XCUIElement.ElementType.button.rawValue, "Settings"))
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        query.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
          || (app.buttons["navigation.menu"].exists && app.buttons["navigation.menu"].isHittable)
      }, object: nil)
    guard XCTWaiter.wait(for: [ready], timeout: 10) == .completed else {
      XCTFail("Settings navigation did not become available.")
      throw NavigationError.unavailable
    }
    var controls = query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
    if controls.isEmpty {
      let menu = app.buttons["navigation.menu"]
      guard menu.waitForExistence(timeout: 5), menu.isHittable else {
        XCTFail("No visible Settings destination or navigation menu.")
        throw NavigationError.unavailable
      }
      menu.tap()
      let settings = app.buttons["navigation.settings"]
      guard settings.waitForExistence(timeout: 5), settings.isHittable else {
        XCTFail("The navigation menu did not expose Settings.")
        throw NavigationError.unavailable
      }
      controls = [settings]
    }
    guard let selected = controls.last,
      controls.allSatisfy({ $0.frame == selected.frame })
    else {
      XCTFail("Distinct Settings destinations are ambiguous.")
      throw NavigationError.ambiguous
    }
    selected.tap()
  }
}
