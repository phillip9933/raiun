import CoreGraphics
import UIKit
import XCTest

/// Covers the ordinary Debug sample-account boundary and native layout only.
/// This does not establish positive Recents protocol or live-server acceptance.
final class RecentsJourneyTests: XCTestCase {
  private static let sampleLaunchArguments = [
    "--ui-testing", "--ui-theme", "light", "--ui-lock-window-diagnostics",
  ]

  @MainActor
  func testCollectionsNoticesWrapAndAreReachableAtMaximumTextSize() throws {
    continueAfterFailure = false
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["RAIUN_COLLECTIONS_MAXIMUM_TEXT"] == "1",
      "Run after verifying maximum accessibility text size on the disposable Simulator.")
    let app = XCUIApplication()
    app.launchArguments = Self.sampleLaunchArguments
    app.launch()
    defer { app.terminate() }

    for destination in ["favorites", "recents"] {
      try NavigationJourney.open(destination, in: app)
      XCTAssertTrue(app.navigationBars[destination.capitalized].waitForExistence(timeout: 8))
      let list = app.collectionViews.firstMatch
      XCTAssertTrue(list.waitForExistence(timeout: 8))
      let error = app.staticTexts["\(destination).error"]
      for _ in 0..<5 where !error.isHittable { list.swipeUp() }
      capture(app, stage: "maximum-text-\(destination)")
      XCTAssertTrue(error.exists && error.isHittable)
      XCTAssertTrue(error.label.contains("These are sample files."))
      XCTAssertGreaterThan(error.frame.height, 80, "The notice must wrap at the selected size.")
      audit(app, stage: "maximum-text-\(destination)")
    }
  }

  @MainActor
  func testRecentsDisplaysTheSelectedAppearanceBackground() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    defer { app.terminate() }

    func backgroundRed(topBar: String) throws -> Int {
      let appearanceArguments = [
        "-topBarAppearance", topBar, "-compactDockAppearance", "opaque",
        "-menuAppearance", "opaque",
      ]
      app.launchArguments = Self.sampleLaunchArguments + appearanceArguments
      app.launch()
      try NavigationJourney.open("recents", in: app)
      XCTAssertTrue(app.staticTexts["recents.error"].waitForExistence(timeout: 10))
      try XCTSkipUnless(
        FilesBrowserChrome.isCompact(in: app),
        "The bundled wallpaper control uses the compact dock.")
      let screenshot = capture(
        app, stage: "appearance-\(topBar)", additionalArguments: appearanceArguments)

      // The lower canvas stays clear of the header, error and compact dock.
      let image = try XCTUnwrap(screenshot.image.cgImage)
      let region = CGRect(
        x: CGFloat(image.width) * 0.2, y: CGFloat(image.height) * 0.61,
        width: CGFloat(image.width) * 0.6, height: CGFloat(image.height) * 0.2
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
      let pixel = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
      let red = Int(pixel.pointee)
      app.terminate()
      return red
    }

    let opaque = try backgroundRed(topBar: "opaque")
    let clear = try backgroundRed(topBar: "clear")
    XCTAssertGreaterThan(opaque - clear, 12, "The bundled landscape must appear behind Recents.")
  }

  @MainActor
  func testRecentOpensThroughFilesFromDockAndHistory() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "light", "--ui-recents-open-test"]
    app.launch()
    defer { app.terminate() }

    try NavigationJourney.open("recents", in: app)
    assertRecentOpenReachesFilesPreview(in: app)

    app.terminate()
    app.launch()
    try FilesToolbarNavigation.openViewAndHistory(in: app)
    let recents = app.buttons["files.recents"]
    XCTAssertTrue(recents.waitForExistence(timeout: 5))
    XCTAssertTrue(recents.isHittable)
    recents.tap()
    assertRecentOpenReachesFilesPreview(in: app)
  }

  @MainActor
  func testRecentRowActionsStayAvailable() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    defer { app.terminate() }

    for (layout, nextLayoutLabel) in [("list", "Condensed list"), ("tiles", "Detailed list")] {
      app.launchArguments =
        Self.sampleLaunchArguments + [
          "--ui-recents-open-test", "-AppleLanguages", "(en)", "-browserFileLayout", layout,
        ]
      app.launch()
      try NavigationJourney.open("recents", in: app)
      let layoutButton = app.buttons["recents.view-toggle"]
      XCTAssertTrue(layoutButton.waitForExistence(timeout: 8), layout)
      XCTAssertEqual(layoutButton.label, nextLayoutLabel)
      let row = app.buttons["recents.open-file"]
      XCTAssertTrue(row.waitForExistence(timeout: 8), layout)
      XCTAssertTrue(row.isHittable, layout)
      XCTAssertTrue(row.label.contains("Project plan.pdf"), layout)

      let actions = app.buttons["recents.row.actions"]
      XCTAssertTrue(actions.waitForExistence(timeout: 5), layout)
      XCTAssertTrue(actions.isHittable, layout)
      actions.tap()

      let panel = app.descendants(matching: .any)["recents.row.actions-panel"]
      let showInFolder = panel.buttons["Show in folder"]
      let available = showInFolder.waitForExistence(timeout: 5) && showInFolder.isHittable
      if !available {
        let details = XCTAttachment(string: app.debugDescription)
        details.name = "recents-row-actions-\(layout)-hierarchy"
        details.lifetime = .keepAlways
        add(details)
      }
      let screenshot = XCTAttachment(screenshot: app.screenshot())
      screenshot.name = "recents-row-actions-\(layout)"
      screenshot.lifetime = .keepAlways
      add(screenshot)
      XCTAssertTrue(available, layout)
      let remove = panel.buttons["Remove from Recents"]
      XCTAssertTrue(remove.exists && remove.isHittable, layout)
      let close = panel.buttons["Close actions"]
      XCTAssertTrue(close.exists && close.isHittable, layout)
      XCTAssertFalse(app.staticTexts["Opening Raiun"].exists, layout)
      XCTAssertFalse(app.staticTexts["Preparing protected app data…"].exists, layout)
      XCTAssertTrue(row.isHittable, layout)

      close.tap()
      let dismissed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == false"), object: panel)
      XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, layout)
      XCTAssertTrue(row.exists && row.isHittable, layout)
      XCTAssertTrue(row.label.contains("Project plan.pdf"), layout)
      XCTAssertTrue(actions.isHittable, layout)
      XCTAssertFalse(app.staticTexts["Opening Raiun"].exists, layout)
      app.terminate()
    }
  }

  @MainActor
  private func assertRecentOpenReachesFilesPreview(in app: XCUIApplication) {
    let recent = app.buttons["recents.open-file"]
    XCTAssertTrue(recent.waitForExistence(timeout: 10))
    XCTAssertTrue(recent.isHittable)
    XCTAssertTrue(recent.label.contains("Project plan.pdf"))
    recent.tap()
    let preview = app.staticTexts["preview.error"]
    XCTAssertTrue(preview.waitForExistence(timeout: 10))
    XCTAssertEqual(preview.label, "These are sample files. Preview needs a connected server.")
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    XCTAssertTrue(app.buttons["files.item.project-plan"].exists)
    XCTAssertFalse(app.buttons["recents.open-file"].exists)
  }

  @MainActor
  func testSampleRecentsExplainsAccountRequirementAndClosesWithoutChangingFiles() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = Self.sampleLaunchArguments
    app.launch()
    defer { app.terminate() }

    let itemIDs = ["documents", "photos", "project-plan", "travel-photo", "notes"]
    for id in itemIDs {
      XCTAssertTrue(app.buttons["files.item.\(id)"].waitForExistence(timeout: 10), id)
    }
    XCTAssertTrue(FilesBrowserChrome.isAt("Personal", in: app))
    let originalLabels = itemIDs.map { app.buttons["files.item.\($0)"].label }
    let originalFilter = FilesToolbarNavigation.folderSearchValue(in: app)
    capture(app, stage: "personal-before-recents")

    try FilesToolbarNavigation.openViewAndHistory(in: app)
    capture(app, stage: "view-and-history-before-recents")

    let entry = app.buttons["files.recents"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    XCTAssertTrue(entry.isHittable)
    entry.tap()
    XCTAssertTrue(app.navigationBars["Recents"].waitForExistence(timeout: 5))
    let requirement = "These are sample files. Recents needs a connected account."
    let error = app.staticTexts["recents.error"]
    XCTAssertTrue(error.waitForExistence(timeout: 5))
    XCTAssertTrue(error.label.contains(requirement) || app.staticTexts[requirement].exists)
    if FilesBrowserChrome.isCompact(in: app) {
      XCTAssertFalse(app.staticTexts["Alex Morgan"].exists)
      XCTAssertFalse(app.staticTexts["Server: cloud.example.invalid"].exists)
    }
    XCTAssertFalse(app.buttons["Try again"].exists)
    XCTAssertFalse(app.staticTexts["recents.removal-note"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["recents.empty"].exists)
    XCTAssertFalse(app.staticTexts["Show in folder"].exists)
    capture(app, stage: "sample-server-requirement")
    audit(app, stage: "sample-server-requirement")

    let close = app.buttons["recents.close"]
    XCTAssertTrue(close.exists)
    XCTAssertTrue(close.isHittable)
    close.tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: close)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Personal", in: app, timeout: 5))
    for id in itemIDs {
      XCTAssertTrue(app.buttons["files.item.\(id)"].exists, id)
    }
    XCTAssertEqual(itemIDs.map { app.buttons["files.item.\($0)"].label }, originalLabels)
    XCTAssertEqual(FilesToolbarNavigation.folderSearchValue(in: app), originalFilter)
    capture(app, stage: "personal-unchanged-after-close")

    try NavigationJourney.open("transfers", in: app)
    XCTAssertTrue(app.staticTexts["No transfers"].waitForExistence(timeout: 5))
    capture(app, stage: "transfers-remain-empty")
  }

  @MainActor
  @discardableResult
  private func capture(
    _ app: XCUIApplication, stage: String, additionalArguments: [String] = []
  ) -> XCUIScreenshot {
    XCTAssertEqual(app.launchArguments, Self.sampleLaunchArguments + additionalArguments)
    let provenance = XCTAttachment(
      string: """
        mode=ordinary Debug synthetic sample account; IOS-001
        launch arguments=\(app.launchArguments.joined(separator: " "))
        stage=\(stage)
        Recents sample/server boundary and native layout only
        no positive Recents history or preview fixture
        no live account, credentials, file delivery or mutation acceptance
        """)
    provenance.name = "recents-\(stage)-synthetic-provenance"
    provenance.lifetime = .keepAlways
    add(provenance)
    let screenshot = app.screenshot()
    let screenshotAttachment = XCTAttachment(screenshot: screenshot)
    screenshotAttachment.name = "light-recents-\(stage)-sample-synthetic"
    screenshotAttachment.lifetime = .keepAlways
    add(screenshotAttachment)
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "light-recents-\(stage)-hierarchy-sample-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
    return screenshot
  }

  @MainActor
  private func audit(_ app: XCUIApplication, stage: String) {
    let previousFailureBehavior = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previousFailureBehavior }
    var capturedIssue = false
    do {
      try app.performAccessibilityAudit(for: .all) { issue in
        let element = issue.element
        let details = """
          Synthetic Recents sample boundary: \(stage)
          Type: \(issue.auditType)
          Summary: \(issue.compactDescription)
          Details: \(issue.detailedDescription)
          Element identifier: \(element?.identifier ?? "none")
          Element label: \(element?.label ?? "none")
          Element frame: \(String(describing: element?.frame))
          """
        let attachment = XCTAttachment(string: details)
        attachment.name = "recents-\(stage)-accessibility-issue-synthetic"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        if !capturedIssue {
          capturedIssue = true
          self.capture(app, stage: "\(stage)-accessibility-issue")
        }
        return false
      }
    } catch {
      // Keep every issue unaccepted and record the failure, then check that
      // closing the sheet still preserves Files and leaves Transfers empty.
      XCTFail("The strict synthetic Recents accessibility audit failed at \(stage).")
    }
  }
}
