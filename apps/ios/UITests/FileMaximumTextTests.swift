import XCTest

/// Settled-system-AX5 readability of actual Files, separate from the strict raw
/// audits. CI observes the Simulator setting; this test never changes app fonts.
final class FileMaximumTextTests: XCTestCase {
  private struct Fixture {
    let id: String
    let title: String
    let caption: String
  }

  private struct Geometry {
    let viewport: CGRect
    let row: CGRect
    let title: CGRect
    let caption: CGRect
  }

  @MainActor
  func testAllFiveFilesRemainReadableAtSettledMaximumTextSize() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light"]
    app.launch()
    defer { app.terminate() }
    let list = app.collectionViews["files.list"]
    XCTAssertTrue(list.waitForExistence(timeout: 10))
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    let collapsed = app.buttons["files.search.toggle"].exists
    let filter = FilesToolbarNavigation.folderSearchValue(in: app)
    if collapsed {
      XCTAssertNil(filter)
      XCTAssertTrue(app.buttons["files.search.toggle"].isHittable)
    } else {
      XCTAssertNotNil(filter)
    }
    capture(app, stage: "before")

    let fixtures = [
      Fixture(id: "documents", title: "Documents", caption: "Folder"),
      Fixture(id: "photos", title: "Photos", caption: "Folder"),
      Fixture(id: "travel-photo", title: "Autumn in Kyoto.jpg", caption: "5.1 MB"),
      Fixture(id: "notes", title: "Meeting notes – November.txt", caption: "9 KB"),
      Fixture(id: "project-plan", title: "Project plan.pdf", caption: "2.4 MB"),
    ]
    for fixture in fixtures {
      let geometry = try reveal(fixture, in: list, app: app)
      capture(app, stage: fixture.id + "-fully-visible", geometry: geometry)
      XCTAssertTrue(geometry.viewport.contains(geometry.row))
      XCTAssertTrue(geometry.viewport.contains(geometry.title))
      XCTAssertTrue(geometry.viewport.contains(geometry.caption))
      // Default native evidence measured body/caption at 20.3/14.3 points.
      // Requiring more than double rejects running this at the default size.
      XCTAssertGreaterThan(geometry.title.height, 2 * 20.3, fixture.title)
      XCTAssertGreaterThan(geometry.caption.height, 2 * 14.3, fixture.caption)
    }
    try verifyPinnedFolderSearch(above: list, app: app)
    if collapsed { app.buttons["files.search.close"].tap() }
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    XCTAssertEqual(FilesToolbarNavigation.folderSearchValue(in: app), filter)
    XCTAssertFalse(app.buttons["preview.cancel"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["preview.error"].exists)
    capture(app, stage: "after")
  }

  @MainActor
  private func verifyPinnedFolderSearch(above list: XCUIElement, app: XCUIApplication) throws {
    enum NavigationError: Error { case searchUnavailable }
    let query = try FilesToolbarNavigation.openFolderSearch(in: app)
    let label = app.staticTexts["Search this folder"]
    let screen = app.frame
    let controls: CGRect
    if FilesBrowserChrome.isCompact(in: app) {
      let header = app.descendants(matching: .any)["files.top-search-bar"]
      let browse = app.descendants(matching: .any)["files.browse-toolbar"]
      guard header.exists, browse.exists, !header.frame.isEmpty, !browse.frame.isEmpty else {
        XCTFail("The compact search and browse chrome must exist before measuring Files.")
        throw NavigationError.searchUnavailable
      }
      XCTAssertTrue(screen.contains(header.frame))
      XCTAssertLessThanOrEqual(header.frame.maxY, browse.frame.minY)
      XCTAssertLessThanOrEqual(browse.frame.maxY, list.frame.minY)
      controls = header.frame
    } else {
      let navigation = app.navigationBars["Personal"]
      XCTAssertTrue(navigation.exists)
      let top = max(screen.minY, navigation.frame.maxY)
      controls = CGRect(
        x: screen.minX, y: top, width: screen.width, height: list.frame.minY - top)
    }
    if query.waitForExistence(timeout: 5), label.exists, query.isHittable,
      controls.contains(query.frame), controls.contains(label.frame)
    {
      capture(app, stage: "folder-search-pinned")
      return
    }
    capture(app, stage: "folder-search-obscured")
    XCTFail("The folder search and label must remain fully visible above the file list.")
    throw NavigationError.searchUnavailable
  }

  @MainActor
  private func reveal(_ fixture: Fixture, in list: XCUIElement, app: XCUIApplication) throws
    -> Geometry
  {
    enum VisibilityError: Error { case unavailable }
    let row = list.buttons["files.item." + fixture.id]
    let title = row.staticTexts[fixture.title]
    let caption = row.staticTexts[fixture.caption]
    // Measured, short drags allow a row to fit without requiring all five rows
    // simultaneously on screen. This is bounded navigation, never a retried tap.
    let maximumDrags = 12
    var lastGeometry: Geometry?
    var navigation: [String] = []
    defer {
      let attachment = XCTAttachment(string: navigation.joined(separator: "\n"))
      attachment.name = "files-maximum-text-\(fixture.id)-measured-navigation-synthetic"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    for attempt in 0...maximumDrags {
      let viewport = visibleViewport(list: list, app: app)
      guard viewport.width > 0, viewport.height > 0 else { break }
      let rowFrame = row.exists ? row.frame : nil
      navigation.append(
        "attempt=\(attempt) row=\(String(describing: rowFrame)) viewport=\(viewport)")
      if let frame = rowFrame, frame.width > 0, frame.height > viewport.height {
        capture(app, stage: fixture.id + "-row-exceeds-viewport", geometry: lastGeometry)
        let oversized = XCTAttachment(string: "row=\(frame) viewport=\(viewport)")
        oversized.name = "files-maximum-text-oversized-row"
        oversized.lifetime = .keepAlways
        add(oversized)
        XCTFail("The full row is taller than the usable viewport: " + fixture.title)
        throw VisibilityError.unavailable
      }
      if row.exists, title.exists, caption.exists {
        let geometry = Geometry(
          viewport: viewport, row: row.frame, title: title.frame, caption: caption.frame)
        lastGeometry = geometry
        if [geometry.row, geometry.title, geometry.caption].allSatisfy({
          $0.width > 0 && $0.height > 0 && viewport.contains($0)
        }), row.isHittable {
          return geometry
        }
      }
      guard attempt < maximumDrags else { break }
      var distance = min(96, viewport.height / 5)
      var reverse = false
      if let frame = rowFrame {
        if frame.width > 0, frame.height > 0 {
          // Center within the spare height without jumping across a short
          // full-visibility interval. Unloaded rows retain the fallback step.
          let cushion = min(CGFloat(16), (viewport.height - frame.height) / 2)
          if frame.minY < viewport.minY {
            reverse = true
            distance = min(distance, viewport.minY - frame.minY + cushion)
          } else if frame.maxY > viewport.maxY {
            distance = min(distance, frame.maxY - viewport.maxY + cushion)
          }
        }
      }
      let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
        CGVector(dx: viewport.midX, dy: viewport.midY))
      let end = start.withOffset(CGVector(dx: 0, dy: reverse ? distance : -distance))
      navigation.append("drag=\(reverse ? distance : -distance) velocity=slow endHold=0.2")
      // A released 500-pixel/s drag overshot Notes' full-visibility interval
      // on iOS 18 and alternated directions. Stop the finger before release;
      // keep the same navigation bound and full row/text visibility assertions.
      start.press(
        forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    capture(app, stage: fixture.id + "-visibility-failed", geometry: lastGeometry)
    XCTFail("The full row, title and caption must be visible: " + fixture.title)
    throw VisibilityError.unavailable
  }

  @MainActor
  private func visibleViewport(list: XCUIElement, app: XCUIApplication) -> CGRect {
    var viewport = list.frame.intersection(app.frame)
    guard let upperChrome = FilesBrowserChrome.upperFrame(in: app) else {
      XCTFail("The Files upper chrome is required to measure the visible list.")
      return .null
    }
    let top = max(viewport.minY, upperChrome.maxY)
    viewport = CGRect(
      x: viewport.minX, y: top, width: viewport.width, height: max(0, viewport.maxY - top))
    // SwiftUI's CollectionView can extend behind bottom navigation. Exclude
    // that covered area instead of accepting geometrically hidden content.
    let frame = NavigationObstructions.bottomFrame(in: app)
    if !frame.isNull, frame.intersects(viewport), frame.minY > viewport.minY {
      viewport.size.height = min(viewport.maxY, frame.minY) - viewport.minY
    }
    return viewport
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String, geometry: Geometry? = nil) {
    let scope = XCTAttachment(
      string: """
        mode=ordinary Debug synthetic sample account; IOS-001
        launch arguments=\(app.launchArguments.joined(separator: " "))
        stage=\(stage)
        expected system size=accessibility-extra-extra-extra-large (AX5)
        observed system size must be retained in CI maximum-text-size-observed.log
        real BrowserView/files.list, no app font override or extra fixture mode
        no file activation, credentials, downloads, Quick Look or mutations
        settled visibility checks supplement raw audits and never waive their failures
        viewport=\(String(describing: geometry?.viewport))
        row=\(String(describing: geometry?.row))
        title=\(String(describing: geometry?.title))
        caption=\(String(describing: geometry?.caption))
        """)
    scope.name = "files-maximum-text-\(stage)-synthetic-scope-and-geometry"
    scope.lifetime = .keepAlways
    add(scope)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "files-maximum-text-\(stage)-light-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "files-maximum-text-\(stage)-synthetic-hierarchy"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }
}
