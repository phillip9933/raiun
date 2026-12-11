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
    executionTimeAllowance = 240

    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics", pickerTestArgument,
    ]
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

    // Wait for the Photos library to expose the runner-seeded asset before selection.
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
    try waitForAppearanceAdmission(in: app)
    let previewReady = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true"), object: preview)
    XCTAssertEqual(XCTWaiter.wait(for: [previewReady], timeout: 15), .completed)
    XCTAssertTrue(remove.isHittable)
    XCTAssertTrue(choose.isEnabled)
    capture(app, stage: "photo-applied")

    preview.tap()
    let previewImage = app.images["settings.background.preview.image"]
    let opened = previewImage.waitForExistence(timeout: 10)
    if !opened { capture(app, stage: "preview-unavailable") }
    XCTAssertTrue(opened)
    XCTAssertFalse(previewImage.frame.isEmpty)
    capture(app, stage: "preview-open")
    let back = app.navigationBars.buttons["Appearance"]
    XCTAssertTrue(back.isHittable)
    back.tap()
    try waitForAppearanceAdmission(in: app)
    XCTAssertTrue(remove.waitForExistence(timeout: 5))
    XCTAssertTrue(remove.isHittable)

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
    let photoDate = DateFormatter()
    photoDate.locale = Locale.current
    photoDate.calendar = Calendar.current
    photoDate.timeZone = TimeZone.current
    photoDate.setLocalizedDateFormatFromTemplate("MMMMd")
    let today = photoDate.string(from: Date())
    let nativePhotos = app.images.matching(
      NSPredicate(format: "identifier == %@", "PXGGridLayout-Info"))
    let syntheticPhotos = nativePhotos.matching(
      NSPredicate(format: "label CONTAINS[cd] %@", today))
    let photo = syntheticPhotos.firstMatch
    let photoReady = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true"), object: photo)
    _ = XCTWaiter.wait(for: [photoReady], timeout: 20)
    guard confirmed, cancel.isHittable, controls.count == 1, syntheticPhotos.count == 1,
      photo.isHittable, photo.frame.intersects(app.frame),
      !app.buttons["settings.background.choose"].isHittable
    else {
      capturePickerFailure(app, stage: stage, cancel: cancel)
      XCTFail("The native Photos picker must expose one distinct, hittable photo seeded today.")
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
  private func waitForAppearanceAdmission(in app: XCUIApplication) throws {
    let cover = app.staticTexts["app-lock.heading"]
    let appearance = app.collectionViews["screen.appearance"]
    let ready = NSPredicate { _, _ in
      app.state == .runningForeground && !cover.exists && appearance.exists
    }
    let reached = XCTWaiter.wait(
      for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 20)
    guard reached == .completed else {
      capture(app, stage: "appearance-admission-unavailable")
      XCTFail("Appearance must return to the foreground after App Lock removes its cover.")
      throw JourneyError.unavailable
    }
  }

  @MainActor
  private func capturePickerFailure(_ app: XCUIApplication, stage: String, cancel: XCUIElement) {
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "background-picker-\(stage)-synthetic"
    screenshot.lifetime = .keepAlways
    add(screenshot)

    let bars = app.navigationBars
    let firstBar = bars.firstMatch
    let barSummary =
      firstBar.exists
      ? "count=\(bars.count), frame=\(firstBar.frame), hittable=\(firstBar.isHittable)"
      : "count=\(bars.count), no first navigation bar"
    let nativePhotos = app.images.matching(
      NSPredicate(format: "identifier == %@", "PXGGridLayout-Info"))
    let firstPhoto = nativePhotos.firstMatch
    let photoSummary =
      firstPhoto.exists
      ? "count=\(nativePhotos.count), first frame=\(firstPhoto.frame), "
        + "hittable=\(firstPhoto.isHittable)"
      : "count=\(nativePhotos.count), no first photo"
    let geometry = XCTAttachment(
      string: """
        Synthetic PhotosPicker acceptance diagnostic
        Stage: \(stage)
        App state: \(app.state.rawValue)
        Cancel: \(describe(cancel))
        Navigation bar geometry: \(barSummary)
        Native photo images: \(photoSummary)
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
      ("Choose photo", app.buttons["settings.background.choose"]),
      ("Preview", app.buttons["settings.background.preview"]),
      ("Remove", app.buttons["settings.background.remove"]),
      ("Preview image", app.images["settings.background.preview.image"]),
    ]
    let geometry = elements.map { label, element in "\(label): \(describe(element))" }
      .joined(separator: "\n")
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

  @MainActor
  private func describe(_ element: XCUIElement) -> String {
    guard element.exists else { return "absent" }
    return "enabled=\(element.isEnabled), hittable=\(element.isHittable), frame=\(element.frame)"
  }
}
