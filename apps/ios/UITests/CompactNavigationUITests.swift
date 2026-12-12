import CoreGraphics
import XCTest

final class CompactNavigationUITests: XCTestCase {
  @MainActor
  func testCompactAvatarOpensAccountsDirectlyAndReturnsToFiles() {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    let avatar = app.buttons["files.account-menu"]
    XCTAssertTrue(avatar.waitForExistence(timeout: 5))
    XCTAssertTrue(avatar.isHittable)
    avatar.tap()

    XCTAssertTrue(app.navigationBars["Accounts"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["settings.account.add"].isHittable)
    XCTAssertFalse(app.buttons["settings.appearance-link"].exists)
    capture(app, name: "storm-compact-accounts")
    app.buttons["settings.close"].tap()
    XCTAssertTrue(avatar.waitForExistence(timeout: 5))
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
  }

  @MainActor
  func testAddShowsScanBeforeFolderAndOffersFileFormatsInline() {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-upload-picker-test"])
    defer { app.terminate() }
    let add = app.buttons["files.add"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    add.tap()
    let panel = app.scrollViews["files.add.actions"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    var bottom = panel.frame.minY
    for (id, label) in [
      ("new-file", "New file"), ("upload", "Upload file"), ("scan", "Scan"),
      ("create-folder", "Create folder"),
    ] {
      let action = panel.buttons["files.add." + id]
      XCTAssertTrue(action.waitForExistence(timeout: 5))
      XCTAssertEqual(action.label, label)
      XCTAssertGreaterThanOrEqual(action.frame.minY, bottom)
      XCTAssertLessThanOrEqual(action.frame.maxY, panel.frame.maxY)
      bottom = action.frame.maxY
    }
    // The upload fixture must never admit camera capture or a real draft.
    XCTAssertFalse(panel.buttons["files.add.scan"].isEnabled)
    capture(app, name: "compact-folder-add")
    panel.buttons["files.add.new-file"].tap()
    let back = panel.buttons["files.new-file.back"]
    XCTAssertTrue(back.waitForExistence(timeout: 5))
    for (id, format) in [
      ("text", "Text (.txt)"), ("markdown", "Markdown (.md)"), ("note", "OpenCloud Note (.ocnote)"),
    ] {
      let choice = panel.buttons["files.new-\(id)-draft"]
      XCTAssertTrue(choice.exists)
      XCTAssertEqual(choice.label, format)
      XCTAssertFalse(choice.isEnabled)
    }
    capture(app, name: "compact-new-file-formats")
    back.tap()
    XCTAssertTrue(panel.buttons["files.add.upload"].waitForExistence(timeout: 5))
    XCTAssertFalse(back.exists)
    add.tap()
    XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
  }

  @MainActor
  func testCompactAddAppearsOnAndroidDestinations() {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-upload-picker-test"])
    defer { app.terminate() }
    let add = app.buttons["files.add"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertTrue(add.isHittable)
    XCTAssertGreaterThanOrEqual(add.frame.width, 44)
    XCTAssertGreaterThanOrEqual(add.frame.height, 44)
    add.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
    XCTAssertTrue(app.buttons["files.add.upload"].waitForExistence(timeout: 5))
    add.tap()
    XCTAssertFalse(app.buttons["files.add.upload"].exists)

    for destination in ["recents", "favorites"] {
      app.buttons["navigation." + destination].tap()
      XCTAssertTrue(add.waitForExistence(timeout: 5))
      XCTAssertTrue(add.isHittable)
      XCTAssertGreaterThan(add.frame.midX, app.frame.midX)
    }
    app.buttons["navigation.shares"].tap()
    XCTAssertFalse(add.exists)
    XCTAssertFalse(app.buttons["spaces.create"].exists)
    app.buttons["navigation.spaces"].tap()
    let create = app.buttons["spaces.create"]
    XCTAssertTrue(create.waitForExistence(timeout: 5))
    XCTAssertEqual(create.label, "Create Space")
    XCTAssertFalse(add.exists)
    let spacesTitle = app.staticTexts["files.locations.title"]
    let refresh = app.buttons["files.locations.refresh"]
    XCTAssertTrue(spacesTitle.exists && refresh.isHittable)
    XCTAssertEqual(spacesTitle.label, "Spaces")
    XCTAssertEqual(spacesTitle.frame.midY, refresh.frame.midY, accuracy: 4)
    XCTAssertFalse(app.staticTexts["Locations"].exists)
    XCTAssertFalse(app.buttons["files.view-history"].exists)
    capture(app, name: "storm-compact-spaces-create")
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.023, dy: 0.52))
    let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.52))
    start.press(forDuration: 0.08, thenDragTo: end)
    let offline = app.buttons["navigation.menu.offline"]
    XCTAssertTrue(offline.waitForExistence(timeout: 5))
    offline.tap()
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertTrue(add.isHittable)
    add.tap()
    XCTAssertTrue(app.buttons["files.view-toggle"].waitForExistence(timeout: 5))
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
  }

  @MainActor
  func testFilesShowsSearchSortAndViewControlsAboveTheList() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let search = app.buttons["files.search.toggle"]
    let query = app.textFields["files.search"]
    let sort = app.buttons["files.folder-sort"]
    let view = app.buttons["files.view-toggle"]
    let history = app.buttons["files.view-history"]
    let list = app.collectionViews["files.list"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    XCTAssertTrue(search.isHittable)
    XCTAssertFalse(query.exists)
    XCTAssertTrue(app.descendants(matching: .any)["files.top-search-bar"].exists)
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    for element in [sort, view, history] {
      if !element.isHittable { captureHitFailure(app, name: "files-toolbar") }
      XCTAssertTrue(element.isHittable)
      XCTAssertLessThanOrEqual(search.frame.maxY, element.frame.minY)
    }
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertLessThanOrEqual(view.frame.maxY, list.frame.minY)
    capture(app, name: "storm-personal-search-and-folder-controls")

    view.tap()
    XCTAssertEqual(view.value as? String, "Condensed list")
    XCTAssertTrue(list.exists)
    capture(app, name: "storm-personal-condensed-list")
    view.tap()
    XCTAssertTrue(app.scrollViews["files.grid"].waitForExistence(timeout: 5))
    XCTAssertTrue(search.isHittable)
    view.tap()
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertEqual(view.value as? String, "Detailed list")
    let last = app.buttons["files.item.notes"]
    let add = app.buttons["files.add"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertGreaterThan(add.frame.midX, app.frame.midX)
    XCTAssertLessThanOrEqual(add.frame.maxY, NavigationObstructions.bottomFrame(in: app).minY)
    XCTAssertTrue(FilesReachability.reveal(last, in: list, app: app, above: add))
    XCTAssertLessThanOrEqual(last.frame.maxY, add.frame.minY)
  }

  @MainActor
  func testGlassGridKeepsASelectedTileReadableAndSelectable() {
    continueAfterFailure = false
    let app = launch(extraArguments: [
      "-browserFileLayout", "tiles",
      "-topBarAppearance", "glass",
      "-compactDockAppearance", "glass",
    ])
    defer { app.terminate() }
    let grid = app.scrollViews["files.grid"]
    XCTAssertTrue(grid.waitForExistence(timeout: 8))
    let history = app.buttons["files.view-history"]
    XCTAssertTrue(history.isHittable)
    history.tap()
    let select = app.buttons["files.selection.start"]
    XCTAssertTrue(select.waitForExistence(timeout: 5))
    XCTAssertTrue(select.isHittable)
    select.tap()
    XCTAssertTrue(app.buttons["files.selection.clear"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["0 selected"].exists)
    let tile = app.buttons["files.item.project-plan"]
    XCTAssertTrue(tile.waitForExistence(timeout: 5))
    XCTAssertTrue(FilesReachability.reveal(tile, in: grid, app: app))
    XCTAssertTrue(tile.isEnabled)
    capture(app, name: "storm-glass-grid-before-selection")
    let name = tile.label
    XCTAssertTrue(name.contains("Project plan"))
    XCTAssertTrue(tile.isHittable)
    XCTAssertFalse(tile.isSelected)
    tile.tap()
    capture(app, name: "storm-glass-grid-after-selection")
    XCTAssertTrue(app.staticTexts["1 selected"].waitForExistence(timeout: 5))
    XCTAssertTrue(tile.isSelected)
    XCTAssertEqual(tile.label, name)
    XCTAssertTrue(app.buttons["files.selection.clear"].isHittable)
    capture(app, name: "storm-glass-grid-selected-tile")
    tile.tap()
    XCTAssertTrue(app.staticTexts["0 selected"].waitForExistence(timeout: 5))
    XCTAssertFalse(tile.isSelected)
    app.buttons["files.selection.clear"].tap()
    XCTAssertTrue(grid.exists)
  }

  @MainActor
  func testFilesSearchStaysAboveTheListUntilClosed() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let list = app.collectionViews["files.list"]
    let query = app.textFields["files.search"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertFalse(query.exists)
    let opened = try FilesToolbarNavigation.openFolderSearch(in: app)
    XCTAssertTrue(opened.isHittable)
    XCTAssertLessThanOrEqual(opened.frame.maxY, list.frame.minY)
    let close = app.buttons["files.search.close"]
    XCTAssertTrue(close.isHittable)
    close.tap()
    XCTAssertTrue(query.waitForNonExistence(timeout: 5))
  }

  @MainActor
  func testHomeOpensFromMenuAndPersistsOnlySavedLayout() throws {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-backup-settings-hub"])
    defer { app.terminate() }
    assertPersonalReady(in: app)
    try NavigationJourney.open("home", in: app)
    let page = app.scrollViews["home.page"]
    let customize = app.buttons["home.customize"]
    let start = app.switches["home.customize.startOnHome"]
    let quick = app.buttons["home.quick.personal"]
    XCTAssertTrue(page.waitForExistence(timeout: 5))
    XCTAssertTrue(quick.isHittable)
    XCTAssertTrue(app.buttons["home.quick.transfers"].isHittable)
    capture(app, name: "home-default-sections")
    customize.tap()
    XCTAssertTrue(start.waitForExistence(timeout: 5))
    XCTAssertEqual(start.value as? String, "0")
    setSwitch(start, to: "1")
    app.buttons["home.customize.cancel"].tap()
    XCTAssertTrue(customize.waitForExistence(timeout: 5))
    customize.tap()
    XCTAssertTrue(start.waitForExistence(timeout: 5))
    XCTAssertEqual(start.value as? String, "0")
    setSwitch(start, to: "1")
    let move = app.buttons["home.customize.quickAccess.move-down"]
    XCTAssertTrue(move.isHittable)
    move.tap()
    capture(app, name: "home-customize-reordered")
    app.buttons["home.customize.save"].tap()
    XCTAssertTrue(page.waitForExistence(timeout: 5))
    app.terminate()
    app.launchArguments.append("--ui-keep-home-layout")
    app.launch()
    XCTAssertTrue(page.waitForExistence(timeout: 10))
    XCTAssertLessThan(app.buttons["home.open.recents"].frame.maxY, quick.frame.minY)
    XCTAssertTrue(quick.isHittable)
    quick.tap()
    assertPersonalReady(in: app)
  }

  @MainActor
  func testTimelineUsesCurrentFolderAndRestoresList() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    let type = app.buttons["files.filter.type"]
    XCTAssertTrue(type.waitForExistence(timeout: 10))
    type.tap()
    app.buttons["files.filter.photo-timeline"].tap()
    let timeline = app.scrollViews["files.photo-timeline"]
    XCTAssertTrue(timeline.waitForExistence(timeout: 5))
    let photo = app.buttons["files.photo-timeline.item.travel-photo"]
    XCTAssertTrue(photo.waitForExistence(timeout: 5))
    XCTAssertTrue(photo.isHittable)
    XCTAssertEqual(photo.label, "Autumn in Kyoto.jpg")
    XCTAssertFalse(app.buttons["files.photo-timeline.item.project-plan"].exists)
    XCTAssertTrue(app.staticTexts["files.photo-timeline.day"].exists)
    capture(app, name: "folder-photo-timeline")
    app.buttons["files.filter.show-files"].tap()
    XCTAssertTrue(type.waitForExistence(timeout: 5))
    XCTAssertTrue(app.collectionViews["files.list"].exists)
    XCTAssertEqual(app.buttons["files.view-toggle"].value as? String, "Detailed list")
    XCTAssertFalse(timeline.exists)
    type.tap()
    app.buttons["files.filter.media-timeline"].tap()
    XCTAssertTrue(photo.waitForExistence(timeout: 5))
    let layout = app.buttons["files.view-toggle"]
    XCTAssertEqual(layout.value as? String, "Media timeline")
    layout.tap()
    XCTAssertTrue(app.collectionViews["files.list"].waitForExistence(timeout: 5))
    XCTAssertEqual(layout.value as? String, "Detailed list")
  }

  @MainActor
  func testLocalChecksOnEmptyDownloadSetDoNotChangeFolder() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    assertPersonalReady(in: app)
    app.buttons["files.view-history"].tap()
    let checks = app.buttons["files.local-checks"]
    let panel = app.scrollViews["files.view-history.actions"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    if !checks.isHittable { panel.swipeUp() }
    XCTAssertTrue(checks.isHittable)
    checks.tap()
    let duplicates = app.buttons["files.local-checks.duplicates"]
    let empty = app.staticTexts["files.local-checks.empty"]
    XCTAssertTrue(duplicates.waitForExistence(timeout: 5))
    duplicates.tap()
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    capture(app, name: "local-checks-no-downloads")
    let images = app.switches["files.local-checks.images"]
    XCTAssertEqual(images.value as? String, "0")
    setSwitch(images, to: "1")
    XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
    let field = app.textFields["files.local-checks.query"]
    field.tap()
    field.typeText("fixture")
    XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
    field.typeText("\n")
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    let done = app.buttons["files.local-checks.done"]
    XCTAssertTrue(done.isHittable)
    done.tap()
    XCTAssertTrue(done.waitForNonExistence(timeout: 15))
    assertPersonalReady(in: app)
    XCTAssertTrue(app.buttons["files.item.project-plan"].exists)
  }

  @MainActor
  private func assertPersonalReady(
    in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
  ) {
    // Match the destination in a single query. Running the entire chrome check
    // inside a polling predicate can time out mid-query on the SE.
    let personal = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND value == %@", "files.all-spaces", "Personal")
    ).firstMatch
    let found = personal.waitForExistence(timeout: 15)
    let complete = found && hasPersonalChrome(in: app)
    if !complete { captureHitFailure(app, name: "personal-after-transition") }
    XCTAssertTrue(complete, "Expected the complete Personal browser", file: file, line: line)
  }

  /// Keep the FilesBrowserChrome checks together. Querying these seven attributes
  /// independently made one SE run spend 34 seconds just reading the initial toolbar.
  @MainActor
  private func hasPersonalChrome(in app: XCUIApplication) -> Bool {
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
  func testResetFolderViewAndSortRestoresBothDefaults() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    let layout = app.buttons["files.view-toggle"]
    let sort = app.buttons["files.folder-sort"]
    XCTAssertTrue(layout.waitForExistence(timeout: 10))
    XCTAssertEqual(layout.value as? String, "Detailed list")
    layout.tap()
    XCTAssertEqual(layout.value as? String, "Condensed list")
    sort.tap()
    app.buttons["files.folder-sort.size"].tap()
    XCTAssertEqual(sort.value as? String, "Size Ascending")
    sort.tap()
    let reset = app.buttons["files.reset-folder-view-sort"]
    XCTAssertTrue(reset.waitForExistence(timeout: 5))
    if !reset.isHittable { app.scrollViews["files.folder-sort.actions"].swipeUp() }
    XCTAssertTrue(reset.isHittable)
    reset.tap()
    XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
    XCTAssertEqual(layout.value as? String, "Detailed list")
    XCTAssertEqual(sort.value as? String, "Name Ascending")
  }

  @MainActor
  func testFolderSortSurvivesVisitingSettings() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let sort = app.buttons["files.folder-sort"]
    XCTAssertTrue(sort.waitForExistence(timeout: 5))
    XCTAssertTrue(sort.isHittable)
    XCTAssertEqual(sort.value as? String, "Name Ascending")
    sort.tap()
    let size = app.buttons["files.folder-sort.size"]
    XCTAssertTrue(size.waitForExistence(timeout: 5))
    XCTAssertTrue(size.isHittable)
    size.tap()
    XCTAssertTrue(size.waitForNonExistence(timeout: 5))
    XCTAssertEqual(sort.value as? String, "Size Ascending")

    app.buttons["navigation.menu"].tap()
    let settings = app.buttons["navigation.settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    XCTAssertTrue(settings.isHittable)
    settings.tap()
    let close = app.navigationBars["Settings"].buttons["Close"]
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    XCTAssertFalse(sort.exists)
    close.tap()
    XCTAssertTrue(sort.waitForExistence(timeout: 5))
    XCTAssertTrue(sort.isHittable)
    XCTAssertEqual(sort.value as? String, "Size Ascending")
  }

  @MainActor
  func testFolderSelectionReplacesSearchAndKeepsSampleFilesReadOnly() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let history = app.buttons["files.view-history"]
    XCTAssertTrue(history.waitForExistence(timeout: 5))
    XCTAssertTrue(history.isHittable)
    history.tap()
    let start = app.buttons["files.selection.start"]
    XCTAssertTrue(start.waitForExistence(timeout: 5))
    start.tap()

    let clear = app.buttons["files.selection.clear"]
    let keep = app.buttons["files.selection.keep-offline"]
    let favorite = app.buttons["files.selection.favorite"]
    XCTAssertTrue(clear.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["files.search.toggle"].exists)
    XCTAssertFalse(keep.isEnabled)
    XCTAssertFalse(favorite.isEnabled)
    XCTAssertTrue(app.staticTexts["0 selected"].exists)

    let document = app.buttons["files.item.project-plan"]
    let list = app.collectionViews["files.list"]
    XCTAssertTrue(FilesReachability.reveal(document, in: list, app: app))
    document.tap()
    XCTAssertTrue(document.isSelected)
    XCTAssertTrue(app.staticTexts["1 selected"].exists)
    XCTAssertFalse(keep.isEnabled)
    XCTAssertFalse(favorite.isEnabled)
    capture(app, name: "storm-files-offline-selection")
    document.tap()
    XCTAssertTrue(app.staticTexts["0 selected"].exists)

    clear.tap()
    XCTAssertTrue(history.waitForExistence(timeout: 5))
    XCTAssertFalse(clear.exists)
    XCTAssertTrue(app.buttons["files.search.toggle"].exists)
  }

  @MainActor
  func testMenuOpensFromTheLeadingEdgeAndClosesWithItsOwnControl() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let menu = app.buttons["navigation.menu"]
    let close = app.buttons["navigation.drawer.close"]
    let settings = app.buttons["navigation.settings"]
    let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.52))
    let widerStart = edge.withOffset(CGVector(dx: 30, dy: 0))
    let shortEnd = edge.withOffset(CGVector(dx: 48, dy: 0))
    let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.63, dy: 0.52))
    assertDrawerClosed(in: app, underlyingControl: menu, stage: "drawer-before-short-drag")
    widerStart.press(forDuration: 0.08, thenDragTo: shortEnd)
    assertDrawerClosed(in: app, underlyingControl: menu, stage: "drawer-after-short-drag")
    widerStart.press(forDuration: 0.08, thenDragTo: end)
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    XCTAssertTrue(settings.isHittable)
    XCTAssertFalse(menu.isHittable)
    XCTAssertLessThan(settings.frame.midX, app.frame.midX)
    XCTAssertGreaterThan(
      settings.frame.minY, app.buttons["navigation.menu.transfers"].frame.maxY)
    XCTAssertTrue(app.staticTexts["Personal storage"].exists)
    capture(app, name: "storm-leading-navigation-drawer")
    let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.52))
    let dragBack = app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.52))
    dragStart.press(forDuration: 0.08, thenDragTo: dragBack)
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    assertDrawerClosed(in: app, underlyingControl: menu, stage: "drawer-after-reverse-drag")
    XCTAssertFalse(settings.exists)
    menu.tap()
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    close.tap()
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    assertDrawerClosed(in: app, underlyingControl: menu, stage: "drawer-after-close-button")
    XCTAssertFalse(settings.exists)
  }

  @MainActor
  func testClosingDrawerAcrossAnActionDoesNotOpenIt() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    assertPersonalReady(in: app)
    let menu = app.buttons["navigation.menu"]
    menu.tap()
    let row = app.buttons["navigation.menu.transfers"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    XCTAssertTrue(row.isHittable)
    let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
    let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
    start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    assertDrawerClosed(in: app, underlyingControl: menu, stage: "drawer-from-action")
    assertPersonalReady(in: app)
    XCTAssertTrue(app.buttons["files.item.project-plan"].isHittable)
    menu.tap()
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    XCTAssertTrue(row.isEnabled)
    app.buttons["navigation.drawer.close"].tap()
    assertDrawerClosed(in: app, underlyingControl: menu, stage: "drawer-reopened-after-action-drag")
  }

  @MainActor
  func testRootAccountSearchOpensInlineWithoutLeavingFiles() throws {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-space-discovery-failure"])
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let refresh = app.buttons["files.locations.refresh"]
    XCTAssertTrue(refresh.waitForExistence(timeout: 5))
    let open = app.buttons["files.search-account"]
    XCTAssertTrue(open.isHittable)
    open.tap()
    let query = app.textFields["search.account.query"]
    XCTAssertTrue(query.waitForExistence(timeout: 5))
    XCTAssertTrue(query.isHittable)
    XCTAssertTrue(app.descendants(matching: .any)["files.top-search-bar"].exists)
    XCTAssertFalse(app.navigationBars["Search"].exists)
    XCTAssertFalse(refresh.exists)
    query.typeText("plan")
    let unavailable = app.staticTexts["search.account.error"]
    XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
    XCTAssertTrue(unavailable.label.contains("Account-wide search needs a connected server."))
    let close = app.buttons["search.account.close"]
    XCTAssertTrue(close.isHittable)
    close.tap()
    XCTAssertTrue(refresh.waitForExistence(timeout: 5))
    XCTAssertFalse(query.exists)
  }

  @MainActor
  func testSpacesFailureShowsRefreshAndDrawerStillOpensFromTheEdge() {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-space-discovery-failure"])
    defer { app.terminate() }
    let refresh = app.buttons["files.locations.refresh"]
    XCTAssertTrue(refresh.waitForExistence(timeout: 5))
    if !refresh.isHittable { captureHitFailure(app, name: "spaces-refresh") }
    XCTAssertTrue(refresh.isHittable)
    XCTAssertTrue(app.staticTexts["Couldn't load Spaces"].exists)
    XCTAssertFalse(app.staticTexts["No Spaces available"].exists)
    guard app.descendants(matching: .any)["navigation.dock"].exists else { return }
    XCTAssertTrue(app.descendants(matching: .any)["files.top-search-bar"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["files.browse-toolbar"].exists)
    XCTAssertFalse(app.buttons["files.view-history"].exists)
    XCTAssertFalse(app.buttons["files.view-toggle"].exists)

    let close = app.buttons["navigation.drawer.close"]
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.52))
    let vertical = app.coordinate(withNormalizedOffset: CGVector(dx: 0.026, dy: 0.82))
    let inward = app.coordinate(withNormalizedOffset: CGVector(dx: 0.63, dy: 0.52))
    start.press(forDuration: 0.08, thenDragTo: vertical)
    assertDrawerClosed(in: app, underlyingControl: refresh, stage: "drawer-after-vertical-drag")
    start.press(forDuration: 0.08, thenDragTo: inward)
    XCTAssertTrue(close.waitForExistence(timeout: 5))
    close.tap()
    assertDrawerClosed(in: app, underlyingControl: refresh, stage: "drawer-returns-to-spaces")
  }

  @MainActor
  private func assertDrawerClosed(
    in app: XCUIApplication, underlyingControl: XCUIElement, stage: String,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    let close = app.buttons["navigation.drawer.close"]
    let disappeared = close.waitForNonExistence(timeout: 15)
    let underlyingIsHittable = underlyingControl.isHittable
    if !disappeared || !underlyingIsHittable { captureHitFailure(app, name: stage) }
    XCTAssertTrue(
      underlyingIsHittable, "The underlying screen must accept taps.", file: file, line: line)
    XCTAssertTrue(
      disappeared, "The closed drawer must leave the accessibility tree.", file: file, line: line)
  }

  @MainActor
  func testSpacesSignInFailureCanOpenAddAccountForTheSameServer() {
    continueAfterFailure = false
    let app = launch(extraArguments: [
      "--ui-space-sign-in-required", "--ui-lock-window-diagnostics",
    ])
    defer { app.terminate() }
    let addAccount = app.buttons["files.locations.add-account"]
    XCTAssertTrue(addAccount.waitForExistence(timeout: 5))
    XCTAssertTrue(addAccount.isHittable)
    addAccount.tap()

    let server = app.textFields["login.server"]
    let formOpened = server.waitForExistence(timeout: 5)
    if !formOpened { captureHitFailure(app, name: "add-account-form") }
    XCTAssertTrue(formOpened)
    XCTAssertEqual(server.value as? String, "https://cloud.example.invalid")
    let cancel = app.buttons["login.cancel"]
    XCTAssertTrue(cancel.isHittable)
    cancel.tap()
    XCTAssertTrue(addAccount.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Couldn't load Spaces"].exists)
  }

  @MainActor
  func testVerifiedAccountSignInKeepsItsServerAndSignInMethod() {
    continueAfterFailure = false
    let app = launch(
      extraArguments: ["--ui-space-verified-sign-in-required", "--ui-lock-window-diagnostics"])
    defer { app.terminate() }
    let reauthorize = app.buttons["files.locations.sign-in-again"]
    XCTAssertTrue(reauthorize.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["files.locations.add-account"].exists)
    reauthorize.tap()

    let server = app.textFields["login.server"]
    let formOpened = server.waitForExistence(timeout: 5)
    if !formOpened { captureHitFailure(app, name: "sign-in-again-form") }
    XCTAssertTrue(formOpened)
    XCTAssertEqual(server.value as? String, "https://cloud.example.invalid")
    XCTAssertFalse(server.isEnabled)
    XCTAssertFalse(app.switches["Use an app password"].exists)
    XCTAssertTrue(app.navigationBars["Sign in again"].exists)
    let privateBrowser = app.switches["login.private-browser"]
    XCTAssertTrue(privateBrowser.isHittable && privateBrowser.isEnabled)
    XCTAssertEqual(privateBrowser.value as? String, "0")
    // iOS 18 can expose the label and trailing switch as one full-width element.
    privateBrowser.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    let switchedOn = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", "1"), object: privateBrowser)
    let switchedOnResult = XCTWaiter.wait(for: [switchedOn], timeout: 5)
    if switchedOnResult != .completed { captureHitFailure(app, name: "private-sign-in-switch") }
    XCTAssertEqual(switchedOnResult, .completed)
    app.buttons["login.cancel"].tap()
    XCTAssertTrue(reauthorize.waitForExistence(timeout: 5))
    reauthorize.tap()
    XCTAssertTrue(privateBrowser.waitForExistence(timeout: 5))
    XCTAssertEqual(privateBrowser.value as? String, "0")
    app.buttons["login.cancel"].tap()
  }

  @MainActor
  func testSampleSharesDoesNotAdmitAccountInventory() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }

    try NavigationJourney.open("shares", in: app)
    XCTAssertTrue(app.navigationBars["Shares"].waitForExistence(timeout: 5))
    for category in ["received", "outgoing", "links"] {
      let button = app.buttons["shares.category.\(category)"]
      XCTAssertTrue(button.waitForExistence(timeout: 5))
      XCTAssertFalse(button.isEnabled)
    }
    XCTAssertFalse(app.descendants(matching: .any)["shares.inventory.outgoing"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["shares.inventory.links"].exists)
    XCTAssertFalse(app.buttons["shares.inventory.refresh"].exists)
  }

  @MainActor
  func testDockHasRoomForAllFivePinnedDestinations() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let dock = app.descendants(matching: .any)["navigation.dock"]
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "spaces"])
    capture(app, name: "storm-five-dock-items")
  }

  @MainActor
  func testCancelKeepsTheCurrentPins() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    try openAppearance(in: app)
    let editor = app.buttons["settings.tab-order"]
    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    let unpin = app.switches["settings.tab-order.spaces.pin"]
    let pinOffline = app.switches["settings.tab-order.offline.pin"]
    revealTabSwitch(unpin, in: app)
    XCTAssertEqual(unpin.value as? String, "1")
    XCTAssertFalse(pinOffline.isEnabled)
    let reorder = app.buttons["settings.tab-order.reorder"]
    XCTAssertTrue(reorder.isHittable)
    reorder.tap()
    XCTAssertTrue(unpin.isHittable)
    XCTAssertEqual(unpin.value as? String, "1")
    capture(app, name: "bottom-navigation-reorder-with-pin-switches")
    reorder.tap()
    setSwitch(unpin, to: "0")
    revealTabSwitch(pinOffline, in: app)
    XCTAssertTrue(pinOffline.isEnabled)
    XCTAssertEqual(pinOffline.value as? String, "0")
    setSwitch(pinOffline, to: "1")
    capture(app, name: "bottom-navigation-pins-and-order")
    app.buttons["settings.tab-order.cancel"].tap()
    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    revealTabSwitch(unpin, in: app)
    XCTAssertFalse(pinOffline.isEnabled)
  }

  @MainActor
  func testInlineTabReorderCancelKeepsTheOriginalOrder() throws {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-lock-window-diagnostics"])
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    try openAppearance(in: app)
    let editor = app.buttons["settings.tab-order"]
    let reorder = app.buttons["settings.tab-order.reorder"]
    let recents = app.switches["settings.tab-order.recents.pin"]
    let favorites = app.switches["settings.tab-order.favorites.pin"]
    let moveDown = app.buttons["settings.tab-order.recents.move-down"]
    let moveUp = app.buttons["settings.tab-order.recents.move-up"]
    let cancel = app.buttons["settings.tab-order.cancel"]

    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    XCTAssertTrue(reorder.waitForExistence(timeout: 5))
    XCTAssertFalse(moveDown.exists)
    XCTAssertEqual(reorder.label, "Use arrows")
    capture(app, name: "bottom-navigation-native-handles")
    reorder.tap()

    XCTAssertTrue(moveDown.waitForExistence(timeout: 5))
    XCTAssertEqual(reorder.label, "Use drag handles")
    XCTAssertTrue(moveDown.isHittable && moveDown.isEnabled)
    XCTAssertFalse(moveUp.isEnabled)
    XCTAssertTrue(recents.isHittable && favorites.isHittable)
    XCTAssertLessThan(recents.frame.minY, favorites.frame.minY)
    XCTAssertGreaterThanOrEqual(moveDown.frame.width, 44)
    XCTAssertGreaterThanOrEqual(moveDown.frame.height, 44)
    XCTAssertTrue(app.frame.contains(moveDown.frame))
    // UIKit can report the entire labelled row as the switch's accessibility frame.
    // Check the action's actual effect and keep the layout evidence from before the tap.
    capture(app, name: "bottom-navigation-inline-move-controls")
    let frames = XCTAttachment(
      string:
        "Recents switch \(recents.frame), move up \(moveUp.frame), move down \(moveDown.frame)")
    frames.name = "bottom-navigation-inline-move-frames"
    frames.lifetime = .keepAlways
    add(frames)
    XCTAssertLessThanOrEqual(moveUp.frame.maxX, moveDown.frame.minX)
    XCTAssertEqual(recents.value as? String, "1")
    moveDown.tap()
    XCTAssertEqual(recents.value as? String, "1")
    XCTAssertLessThan(favorites.frame.minY, recents.frame.minY)
    capture(app, name: "bottom-navigation-inline-reordered-draft")
    cancel.tap()

    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    XCTAssertTrue(reorder.waitForExistence(timeout: 5))
    reorder.tap()
    XCTAssertTrue(recents.waitForExistence(timeout: 5))
    XCTAssertLessThan(recents.frame.minY, favorites.frame.minY)
    cancel.tap()
  }

  @MainActor
  func testInlineTabReorderSaveSurvivesRelaunchAndCanBeReversed() throws {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-lock-window-diagnostics"])
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }

    let editor = app.buttons["settings.tab-order"]
    let reorder = app.buttons["settings.tab-order.reorder"]
    let recents = app.switches["settings.tab-order.recents.pin"]
    let favorites = app.switches["settings.tab-order.favorites.pin"]
    let moveDown = app.buttons["settings.tab-order.recents.move-down"]
    let moveUp = app.buttons["settings.tab-order.recents.move-up"]
    let save = app.buttons["settings.tab-order.save"]
    try openAppearance(in: app)
    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    XCTAssertTrue(reorder.waitForExistence(timeout: 5))
    reorder.tap()
    XCTAssertTrue(moveDown.waitForExistence(timeout: 5))
    XCTAssertLessThan(recents.frame.minY, favorites.frame.minY)
    moveDown.tap()
    XCTAssertLessThan(favorites.frame.minY, recents.frame.minY)
    save.tap()

    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()
    let dock = app.descendants(matching: .any)["navigation.dock"]
    let swappedOrder = ["favorites", "recents", "personal", "shares", "spaces"]
    assertDock(dock, keys: swappedOrder)
    app.terminate()
    app.launch()
    assertDock(dock, keys: swappedOrder)

    try openAppearance(in: app)
    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    XCTAssertTrue(reorder.waitForExistence(timeout: 5))
    reorder.tap()
    XCTAssertTrue(moveUp.waitForExistence(timeout: 5))
    XCTAssertTrue(moveUp.isHittable && moveUp.isEnabled)
    moveUp.tap()
    XCTAssertLessThan(recents.frame.minY, favorites.frame.minY)
    save.tap()
  }

  @MainActor
  func testSavedPinsSurviveLaunchAndUnpinnedDestinationsStayInMenu() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    let dock = app.descendants(matching: .any)["navigation.dock"]
    try openAppearance(in: app)
    try changePins(in: app, remove: "spaces", add: "offline")
    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "offline"])
    let menu = app.buttons["navigation.menu"]
    XCTAssertTrue(menu.isHittable)
    menu.tap()
    XCTAssertTrue(app.buttons["navigation.menu.spaces"].isHittable)
    XCTAssertTrue(app.buttons["navigation.menu.transfers"].isHittable)
    XCTAssertTrue(app.buttons["navigation.settings"].isHittable)
    XCTAssertFalse(app.buttons["navigation.menu.offline"].exists)

    app.terminate()
    app.launch()
    assertDock(dock, keys: ["recents", "favorites", "personal", "shares", "offline"])
  }

  @MainActor
  func testReversingSavedPinsRestoresSpacesToTheDock() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    try openAppearance(in: app)
    try changePins(in: app, remove: "spaces", add: "offline")
    try changePins(in: app, remove: "offline", add: "spaces")
    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()
    assertDock(
      app.descendants(matching: .any)["navigation.dock"],
      keys: ["recents", "favorites", "personal", "shares", "spaces"])
  }

  @MainActor
  func testDockAppearanceChoicePersists() throws {
    continueAfterFailure = false
    let app = launch(extraArguments: ["--ui-lock-window-diagnostics"])
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    try openGlass(in: app)
    let dock = app.switches["settings.dock-appearance"]
    let slider = app.sliders["settings.dock-appearance.opacity"]
    XCTAssertTrue(dock.waitForExistence(timeout: 5))
    if dock.value as? String == "1" { setSwitch(dock, to: "0") }
    XCTAssertFalse(slider.exists)
    setSwitch(dock, to: "1")
    XCTAssertTrue(slider.waitForExistence(timeout: 5))
    XCTAssertEqual(slider.normalizedSliderPosition, 0.5, accuracy: 0.01)
    slider.adjust(toNormalizedSliderPosition: 1)
    XCTAssertEqual(slider.normalizedSliderPosition, 1, accuracy: 0.01)
    app.navigationBars["Glass"].buttons["Appearance"].tap()
    app.navigationBars["Appearance"].buttons["Settings"].tap()
    app.buttons["settings.close"].tap()
    capture(app, name: "storm-blurred-custom-dock")
    let menu = app.buttons["navigation.menu"]
    let navigationDock = app.descendants(matching: .any)["navigation.dock"]
    XCTAssertTrue(navigationDock.waitForExistence(timeout: 5))
    if !menu.isHittable || navigationDock.frame.intersects(menu.frame) {
      captureHitFailure(app, name: "blurred-dock")
    }
    XCTAssertTrue(menu.isHittable)
    XCTAssertGreaterThan(navigationDock.frame.minY, menu.frame.maxY)

    app.terminate()
    app.launch()
    try openGlass(in: app)
    XCTAssertTrue(slider.waitForExistence(timeout: 5))
    XCTAssertEqual(slider.normalizedSliderPosition, 1, accuracy: 0.01)
    setSwitch(dock, to: "0")
    XCTAssertTrue(slider.waitForNonExistence(timeout: 5))
  }

  @MainActor
  func testTopBarAndMenuGlassAdjustIndependently() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    if try checkSidebarIfPresent(app) { return }
    try openGlass(in: app)
    let dock = app.switches["settings.dock-appearance"]
    XCTAssertTrue(dock.waitForExistence(timeout: 5))
    if dock.value as? String == "1" { setSwitch(dock, to: "0") }
    var savedPercent: [String: Int] = [:]
    for key in ["top-bar", "menu"] {
      let prefix = "settings.\(key)-appearance"
      let control = app.switches[prefix]
      let slider = app.sliders[prefix + ".opacity"]
      try revealGlassControl(control, in: app)
      if control.value as? String == "1" { setSwitch(control, to: "0") }
      XCTAssertFalse(slider.exists)
      setSwitch(control, to: "1")
      XCTAssertTrue(slider.waitForExistence(timeout: 5))
      XCTAssertEqual(slider.normalizedSliderPosition, 0.5, accuracy: 0.01)
      try revealGlassControl(slider, in: app)
      let positions: [CGFloat] = [0, 1, key == "menu" ? 0.75 : 0.25]
      for value in positions {
        // The system thumb stretches during a drag. Check continuous adjustment
        // separately from exact selection of the stops, including the two ends.
        if value == 0 || value == 1 {
          slider.adjust(toNormalizedSliderPosition: value)
          XCTAssertEqual(slider.normalizedSliderPosition, value, accuracy: 0.011)
        } else {
          slider.adjust(toNormalizedSliderPosition: 0.5)
          XCTAssertTrue((0.25...0.75).contains(slider.normalizedSliderPosition))
        }
        let target = Int((value * 100).rounded())
        let preset = app.buttons[prefix + ".preset.\(target)"]
        try revealGlassControl(preset, in: app)
        preset.tap()
        XCTAssertTrue(preset.isSelected)
        let actual = Int((slider.normalizedSliderPosition * 100).rounded())
        XCTAssertEqual(actual, target, key)
        savedPercent[key] = actual
      }
    }
    capture(app, name: "storm-glass-independent-settings")
    app.terminate()
    app.launch()
    try openGlass(in: app)
    XCTAssertEqual(dock.value as? String, "0")
    for key in ["menu", "top-bar"] {
      let expected = try XCTUnwrap(savedPercent[key])
      let prefix = "settings.\(key)-appearance"
      let slider = app.sliders[prefix + ".opacity"]
      try revealGlassControl(slider, in: app)
      XCTAssertEqual(Int((slider.normalizedSliderPosition * 100).rounded()), expected)
      setSwitch(app.switches[prefix], to: "0")
      XCTAssertTrue(slider.waitForNonExistence(timeout: 5))
    }
  }

  @MainActor
  private func revealGlassControl(_ control: XCUIElement, in app: XCUIApplication) throws {
    let form = app.collectionViews["settings.glass.controls"]
    for _ in 0..<3 {
      if control.isHittable { return }
      if control.exists && control.frame.midY < form.frame.midY {
        form.swipeDown()
      } else {
        form.swipeUp()
      }
    }
    XCTAssertTrue(control.isHittable)
  }

  @MainActor
  private func openGlass(in app: XCUIApplication) throws {
    try openAppearance(in: app)
    let link = app.buttons["settings.glass"]
    try revealAppearanceSetting(link, in: app)
    link.tap()
    XCTAssertTrue(app.navigationBars["Glass"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.collectionViews["settings.glass.controls"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testColorPaletteSavePersistsAndCancelKeepsTheSavedPalette() throws {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    try openAppearance(in: app)
    let palette = app.buttons["settings.color-palette"]
    let appearance = app.collectionViews["screen.appearance"]
    for _ in 0..<3 where !palette.isHittable { appearance.swipeUp() }
    XCTAssertTrue(palette.isHittable)
    palette.tap()

    let ocean = app.buttons["settings.palette.ocean"]
    XCTAssertTrue(ocean.waitForExistence(timeout: 5))
    ocean.tap()
    XCTAssertTrue(ocean.isSelected)
    app.buttons["settings.palette.save"].tap()

    app.terminate()
    app.launch()
    try openAppearance(in: app)
    for _ in 0..<3 where !palette.isHittable { appearance.swipeUp() }
    XCTAssertTrue(palette.isHittable)
    XCTAssertEqual(palette.value as? String, "Ocean")
    palette.tap()
    let forest = app.buttons["settings.palette.forest"]
    XCTAssertTrue(forest.waitForExistence(timeout: 5))
    forest.tap()
    XCTAssertTrue(forest.isSelected)
    app.buttons["settings.palette.cancel"].tap()
    XCTAssertTrue(palette.waitForExistence(timeout: 5))
    XCTAssertEqual(palette.value as? String, "Ocean")

    palette.tap()
    XCTAssertTrue(ocean.waitForExistence(timeout: 5))
    XCTAssertTrue(ocean.isSelected)
    capture(app, name: "ocean-palette-restored")
    app.buttons["settings.palette.storm"].tap()
    app.buttons["settings.palette.save"].tap()
  }

  @MainActor
  private func launch(extraArguments: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    let arguments = ["--ui-testing", "--ui-theme", "dark"] + extraArguments
    app.launchArguments = arguments + ["--ui-fresh-compact-settings"]
    app.launch()
    // A second launch must read what Save wrote, even if the test later fails.
    app.launchArguments = arguments + ["--ui-keep-pins"]
    return app
  }

  @MainActor
  private func checkSidebarIfPresent(_ app: XCUIApplication) throws -> Bool {
    let personal = app.descendants(matching: .any)["navigation.personal"]
    XCTAssertTrue(personal.waitForExistence(timeout: 10))
    guard !app.descendants(matching: .any)["navigation.dock"].exists else { return false }
    let expected = ["recents", "favorites", "personal", "shares", "spaces", "offline", "transfers"]
    for key in expected {
      XCTAssertTrue(app.descendants(matching: .any)["navigation." + key].exists)
    }
    try openAppearance(in: app)
    XCTAssertFalse(app.buttons["settings.tab-order"].exists)
    XCTAssertFalse(app.buttons["settings.glass"].exists)
    return true
  }

  @MainActor
  private func openAppearance(in app: XCUIApplication) throws {
    try NavigationJourney.open("settings", in: app)
    let row = app.buttons["settings.appearance-link"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    XCTAssertTrue(row.isHittable)
    row.tap()
  }

  @MainActor
  private func revealAppearanceSetting(_ row: XCUIElement, in app: XCUIApplication) throws {
    enum Unavailable: Error { case setting }
    let form = app.collectionViews["screen.appearance"]
    guard form.waitForExistence(timeout: 5) else { throw Unavailable.setting }
    if row.isHittable { return }
    for _ in 0..<4 {
      form.swipeUp()
      if row.isHittable { return }
    }
    XCTFail("The Appearance option must be hittable.")
    throw Unavailable.setting
  }

  @MainActor
  private func changePins(in app: XCUIApplication, remove: String, add: String) throws {
    let editor = app.buttons["settings.tab-order"]
    try revealAppearanceSetting(editor, in: app)
    editor.tap()
    let removePin = app.switches["settings.tab-order.\(remove).pin"]
    let addPin = app.switches["settings.tab-order.\(add).pin"]
    revealTabSwitch(removePin, in: app)
    setSwitch(removePin, to: "0")
    revealTabSwitch(addPin, in: app)
    setSwitch(addPin, to: "1")
    app.buttons["settings.tab-order.save"].tap()
  }

  @MainActor
  private func setSwitch(_ control: XCUIElement, to value: String) {
    XCTAssertTrue(control.isEnabled)
    // UIKit can expose the full List cell as the switch. For pinned rows the
    // trailing 44 points belong to the drag handle. Tap the switch before it.
    let frame = control.frame
    let hasHandle = value == "0" && control.identifier.hasPrefix("settings.tab-order.")
    let inset: CGFloat = hasHandle ? 82 : 38
    let horizontal: CGFloat = frame.width >= 120 ? 1 - inset / frame.width : 0.5
    control.coordinate(withNormalizedOffset: CGVector(dx: horizontal, dy: 0.5)).tap()
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", value), object: control)
    XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
  }

  @MainActor
  private func revealTabSwitch(_ control: XCUIElement, in app: XCUIApplication) {
    let list = app.collectionViews["settings.tab-order.list"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    if control.isHittable { return }
    for _ in 0..<3 {
      list.swipeUp()
      if control.isHittable { return }
    }
    XCTFail("The tab pin switch must be hittable.")
  }

  @MainActor
  private func assertDock(
    _ dock: XCUIElement, keys: [String], file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertTrue(dock.waitForExistence(timeout: 10), file: file, line: line)
    // Read one coherent hierarchy for layout. Hittability still requires a live
    // query for each button, but identifiers and frames do not.
    guard let snapshot = try? dock.snapshot() else {
      return XCTFail("Could not inspect the active dock.", file: file, line: line)
    }
    var pending = snapshot.children
    var measured: [(identifier: String, frame: CGRect)] = []
    while let node = pending.popLast() {
      if node.elementType == .button { measured.append((node.identifier, node.frame)) }
      pending.append(contentsOf: node.children)
    }
    XCTAssertEqual(measured.count, keys.count, file: file, line: line)
    let ordered = measured.sorted { $0.frame.midX < $1.frame.midX }
    XCTAssertEqual(
      ordered.map { $0.identifier }, keys.map { "navigation." + $0 }, file: file, line: line)
    for button in ordered {
      XCTAssertTrue(dock.buttons[button.identifier].isHittable, file: file, line: line)
      XCTAssertGreaterThanOrEqual(button.frame.height, 44, file: file, line: line)
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  private func captureHitFailure(_ app: XCUIApplication, name: String) {
    let label = "compact-files-hit-test-" + name
    capture(app, name: label)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = label + "-hierarchy"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }
}
