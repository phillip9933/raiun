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

/// The compact dock is the authoritative layout marker. Never fall back to a
/// native browser title when the compact custom chrome is missing or incorrect.
enum FilesBrowserChrome {
  @MainActor
  static func isCompact(in app: XCUIApplication) -> Bool {
    app.descendants(matching: .any)["navigation.dock"].exists
  }

  /// Keep the FilesBrowserChrome checks together. Querying these seven attributes
  /// independently made one SE run spend 34 seconds just reading the initial toolbar.
  @MainActor
  private static func hasPersonalChrome(in app: XCUIApplication) -> Bool {
    guard let snapshot = try? app.snapshot() else { return false }
    var pending = snapshot.children
    var dock = false
    var search = false
    var toolbar = false
    var location = false
    while let node = pending.popLast() {
      switch node.identifier {
      case "navigation.dock": dock = true
      case "files.top-search-bar": search = true
      case "files.browse-toolbar": toolbar = true
      case "files.all-spaces" where node.elementType == .button:
        location = node.label == "All spaces" && node.value as? String == "Personal"
      default: break
      }
      pending.append(contentsOf: node.children)
    }
    // Keep XCTest's native matching rules for the system navigation bar.
    let personalBar = app.navigationBars["Personal"].exists
    return dock ? search && toolbar && location && !personalBar : personalBar
  }

  @MainActor
  static func isAt(_ location: String, in app: XCUIApplication) -> Bool {
    if location == "Personal" { return hasPersonalChrome(in: app) }
    if isCompact(in: app) {
      guard app.descendants(matching: .any)["files.top-search-bar"].exists,
        !app.navigationBars[location].exists
      else { return false }
      if location == "Spaces" {
        let heading = app.staticTexts["files.locations.title"]
        return heading.exists && heading.label == "Spaces"
          && !app.buttons["files.all-spaces"].exists
      }
      let locations = app.buttons["files.all-spaces"]
      return app.descendants(matching: .any)["files.browse-toolbar"].exists
        && locations.exists && locations.label == "All spaces"
        && locations.value as? String == location
    }
    return app.navigationBars[location].exists
  }

  @MainActor
  static func waitForLocation(
    _ location: String, in app: XCUIApplication, timeout: TimeInterval
  ) -> Bool {
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in isAt(location, in: app) }, object: nil)
    return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
  }

  @MainActor
  static func upperFrame(in app: XCUIApplication) -> CGRect? {
    if isCompact(in: app) {
      let browse = app.descendants(matching: .any)["files.browse-toolbar"]
      if browse.exists { return browse.frame.isEmpty ? nil : browse.frame }
      // Selection deliberately replaces the normal browser toolbar. This is an
      // explicit product chrome boundary, never a content/List fallback.
      let selection = app.descendants(matching: .any)["files.selection.toolbar"]
      guard selection.exists, !selection.frame.isEmpty else { return nil }
      return selection.frame
    }
    let locations = app.buttons["files.all-spaces"]
    let folder = locations.exists ? locations.value as? String : nil
    let navigation = app.navigationBars[folder ?? "Spaces"]
    guard navigation.exists, !navigation.frame.isEmpty else { return nil }
    return navigation.frame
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
      guard let upperChrome = FilesBrowserChrome.upperFrame(in: app) else { return false }
      let top = max(listFrame.minY, upperChrome.maxY)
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
    if !app.textFields["files.search"].exists {
      XCTAssertTrue(app.buttons["files.search.toggle"].isHittable)
    } else {
      XCTAssertTrue(app.buttons["files.search-account"].isHittable)
    }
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
    // One AX query per poll, including during slow simulator relaunches.
    let ready = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier IN %@", ["navigation.\(key)", "navigation.menu"])
    ).firstMatch
    if !ready.waitForExistence(timeout: 10) {
      captureSyntheticNavigationFailure(app, context: "navigation-unavailable")
    }
    if let button = try visibleControl(in: direct) {
      button.tap()
      return
    }
    guard menu.exists, menu.isHittable else {
      captureSyntheticNavigationFailure(app, context: "menu-not-hittable")
      XCTFail("The navigation menu must be hittable.")
      throw Unavailable.missing
    }
    menu.tap()
    let id = key == "settings" ? "navigation.settings" : "navigation.menu.\(key)"
    let item = app.buttons[id]
    let drawer = app.scrollViews["navigation.drawer.items"]
    let exists = item.waitForExistence(timeout: 5)
    var hittable = exists && item.isHittable
    if exists, !hittable, drawer.exists {
      for _ in 0..<3 {
        drawer.swipeUp()
        hittable = item.isHittable
        if hittable { break }
      }
    }
    guard hittable else {
      XCTFail("The menu did not expose a hittable destination for \(key).")
      throw Unavailable.missing
    }
    item.tap()
    if key == "settings", app.launchArguments.contains("--ui-testing"),
      !app.collectionViews["screen.settings"].waitForExistence(timeout: 5)
    {
      captureSyntheticNavigationFailure(app, context: "settings-form")
    }
  }

  @MainActor
  private static func captureSyntheticNavigationFailure(_ app: XCUIApplication, context: String) {
    guard app.launchArguments.contains("--ui-testing") else { return }
    XCTContext.runActivity(named: "Capture navigation screen") { activity in
      let screenshot = XCTAttachment(screenshot: app.screenshot())
      screenshot.name = "compact-files-hit-test-\(context)"
      screenshot.lifetime = .keepAlways
      activity.add(screenshot)
      let hierarchy = XCTAttachment(string: app.debugDescription)
      hierarchy.name = "compact-files-hit-test-\(context)-hierarchy"
      hierarchy.lifetime = .keepAlways
      activity.add(hierarchy)
    }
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
