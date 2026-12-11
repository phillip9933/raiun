import CoreGraphics
import XCTest

/// Uses only a single runner-seeded synthetic Simulator photo. This exercises
/// PhotosPicker and the actual appearance controls, not Photos or user media.
final class BackgroundImageJourneyTests: XCTestCase {
  private enum JourneyError: Error { case unavailable }
  private let pickerTestArgument = "--ui-background-image-picker-test"
  private let pickerTestEnvironment = "RAIUN_BACKGROUND_PICKER_ACCEPTANCE"

  @MainActor
  func testSyntheticPhotosPickerApplyPreviewRemove() throws {
    continueAfterFailure = false
    guard ProcessInfo.processInfo.environment[pickerTestEnvironment] == "1" else {
      throw XCTSkip("Run only on a disposable Simulator seeded with one synthetic photo.")
    }

    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light", pickerTestArgument]
    app.launch()
    defer { app.terminate() }
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

    try NavigationJourney.open("settings", in: app)
    let settings = app.collectionViews["screen.settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 10))
    let appearanceLink = app.buttons["settings.appearance-link"]
    for _ in 0..<8 where !appearanceLink.isHittable { settings.swipeUp() }
    XCTAssertTrue(appearanceLink.isHittable)
    appearanceLink.tap()

    let appearance = app.collectionViews["screen.appearance"]
    XCTAssertTrue(appearance.waitForExistence(timeout: 10))
    let choose = app.buttons["settings.background.choose"]
    for _ in 0..<12 where !choose.isHittable { appearance.swipeUp() }
    XCTAssertTrue(choose.waitForExistence(timeout: 5))
    XCTAssertTrue(choose.isHittable)
    XCTAssertTrue(choose.isEnabled, "Wallpaper import requires the admitted active scene.")
    XCTAssertFalse(app.buttons["settings.background.preview"].exists)
    XCTAssertFalse(app.buttons["settings.background.remove"].exists)

    // Let the Photos library finish loading the runner-seeded synthetic asset before selection.
    choose.tap()
    let firstPicker = try uniqueSyntheticPhoto(in: app, stage: "initial-picker")
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    firstPicker.cancel.tap()
    XCTAssertTrue(choose.waitForExistence(timeout: 5))
    XCTAssertTrue(choose.isEnabled)
    XCTAssertFalse(app.buttons["settings.background.preview"].exists)
    XCTAssertFalse(app.buttons["settings.background.remove"].exists)

    // Reopen and select the same sole runner-seeded synthetic photo.
    choose.tap()
    let secondPicker = try uniqueSyntheticPhoto(in: app, stage: "selection-picker")
    secondPicker.photo.tap()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

    let preview = app.buttons["settings.background.preview"]
    let remove = app.buttons["settings.background.remove"]
    XCTAssertTrue(preview.waitForExistence(timeout: 15))
    XCTAssertTrue(remove.waitForExistence(timeout: 5))
    XCTAssertTrue(preview.isHittable)
    XCTAssertTrue(remove.isHittable)

    // Revoke and reload the selected image after import, without backgrounding PhotosPicker.
    backgroundAndReturn(app)
    let previewReady = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true"), object: preview)
    XCTAssertEqual(XCTWaiter.wait(for: [previewReady], timeout: 15), .completed)
    XCTAssertTrue(remove.isHittable)
    XCTAssertTrue(choose.isEnabled)
    capture(app, stage: "photo-applied")

    preview.tap()
    XCTAssertTrue(app.navigationBars["Background image"].waitForExistence(timeout: 5))
    let previewImage = app.images["Background image"]
    XCTAssertTrue(previewImage.waitForExistence(timeout: 5))
    XCTAssertFalse(previewImage.frame.isEmpty)
    capture(app, stage: "preview-open")
    let close = app.navigationBars["Background image"].buttons["Close"]
    XCTAssertTrue(close.isHittable)
    close.tap()
    XCTAssertTrue(preview.waitForExistence(timeout: 5))

    remove.tap()
    let removed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: preview)
    XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 10), .completed)
    XCTAssertFalse(remove.exists)
    XCTAssertTrue(choose.isEnabled)
    capture(app, stage: "photo-removed")
  }

  @MainActor
  private func uniqueSyntheticPhoto(in app: XCUIApplication, stage: String) throws
    -> (cancel: XCUIElement, photo: XCUIElement)
  {
    let controls = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel"))
    let cancel = controls.firstMatch
    let confirmed = cancel.waitForExistence(timeout: 10)
    let nativeCollections = app.collectionViews.matching(
      NSPredicate(format: "NOT (identifier IN %@)", ["screen.settings", "screen.appearance"]))
    let firstPhoto = nativeCollections.cells.firstMatch
    let photoReady = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true"), object: firstPhoto)
    _ = XCTWaiter.wait(for: [photoReady], timeout: 20)
    let photos = nativeCollections.cells.allElementsBoundByIndex.filter {
      $0.isHittable && $0.frame.intersects(app.frame)
    }
    guard confirmed, cancel.isHittable, controls.count == 1, photos.count == 1,
      let photo = photos.first, !app.buttons["settings.background.choose"].isHittable
    else {
      capturePickerFailure(app, stage: stage, cancel: cancel)
      XCTFail("The native Photos picker must expose one distinct, hittable synthetic photo.")
      throw JourneyError.unavailable
    }
    return (cancel, photo)
  }

  @MainActor
  private func backgroundAndReturn(_ app: XCUIApplication) {
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(
      app.state == .runningBackground || app.wait(for: .runningBackground, timeout: 5),
      "The synthetic app must enter the background before the reactivation check.")
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
  }

  @MainActor
  private func capturePickerFailure(_ app: XCUIApplication, stage: String, cancel: XCUIElement) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "background-picker-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)

    let bars = app.navigationBars.allElementsBoundByIndex.prefix(4).map {
      "label=\($0.label), frame=\($0.frame), hittable=\($0.isHittable)"
    }.joined(separator: "\n")
    let collections = app.collectionViews.allElementsBoundByIndex.prefix(4).map { collection in
      let cells = collection.cells.allElementsBoundByIndex
      let visibleCells = cells.filter { $0.isHittable }
      return "frame=\(collection.frame), cells=\(cells.count), hittableCells=\(visibleCells.count)"
    }.joined(separator: "\n")
    let geometry = XCTAttachment(
      string: """
        Synthetic PhotosPicker acceptance diagnostic
        Stage: \(stage)
        App state: \(app.state.rawValue)
        Cancel exists/hittable/frame: \(cancel.exists) / \(cancel.isHittable) / \(cancel.frame)
        Navigation bars (maximum 4):
        \(bars.isEmpty ? "none" : bars)
        Collection views (maximum 4):
        \(collections.isEmpty ? "none" : collections)
        """)
    geometry.name = "background-picker-\(stage)-geometry-synthetic"
    geometry.lifetime = .keepAlways
    add(geometry)
  }

  @MainActor
  private func capture(_ app: XCUIApplication, stage: String) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "background-image-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let elements = [
      app.buttons["settings.background.choose"],
      app.buttons["settings.background.preview"],
      app.buttons["settings.background.remove"],
    ]
    let geometry = elements.map {
      "\($0.identifier): exists=\($0.exists), enabled=\($0.isEnabled), "
        + "frame=\($0.frame)"
    }.joined(separator: "\n")
    let attachment = XCTAttachment(
      string: "Synthetic background image controls\nStage: \(stage)\n\(geometry)")
    attachment.name = "background-image-\(stage)-geometry-synthetic"
    attachment.lifetime = .keepAlways
    add(attachment)
    let error = app.staticTexts["settings.background.error"]
    let errorState = XCTAttachment(string: "Background error visible: \(error.exists)")
    errorState.name = "background-image-\(stage)-error-state-synthetic"
    errorState.lifetime = .keepAlways
    add(errorState)
  }
}
