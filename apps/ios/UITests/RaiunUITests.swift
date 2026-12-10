import XCTest

/// Exercises native SwiftUI with explicit synthetic fixtures, never a server account.
final class RaiunUITests: XCTestCase {
  @MainActor
  func testNormalLaunchRequiresSignIn() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launch()
    XCTAssertTrue(app.textFields["login.server"].waitForExistence(timeout: 10))
    let signIn = app.buttons["login.connect"]
    XCTAssertTrue(signIn.exists)
    XCTAssertFalse(signIn.isEnabled)
    let signInFrame = signIn.frame
    XCTAssertFalse(signInFrame.isEmpty)
    XCTAssertTrue(app.frame.contains(signInFrame), "Sign-in should fit without scrolling.")
    XCTAssertFalse(app.buttons["navigation.personal"].exists)
    capture(app, name: "light-sign-in-default")
  }

  @MainActor
  func testAllSpacesReturnsFromNestedFolderWithoutChangingAccount() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let documents = app.buttons["files.item.documents"]
    XCTAssertTrue(documents.waitForExistence(timeout: 10))
    documents.tap()
    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Documents", in: app, timeout: 5))
    let parent =
      FilesBrowserChrome.isCompact(in: app)
      ? app.buttons["files.folder-up"] : app.buttons["Back"]
    XCTAssertTrue(parent.exists)
    XCTAssertTrue(parent.isHittable)

    let allSpaces = app.buttons["files.all-spaces"]
    XCTAssertTrue(allSpaces.waitForExistence(timeout: 5))
    XCTAssertTrue(allSpaces.isHittable)
    allSpaces.tap()

    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Spaces", in: app, timeout: 5))
    XCTAssertTrue(app.buttons["files.location.personal"].exists)
    XCTAssertTrue(app.staticTexts["Alex Morgan"].exists)
    XCTAssertFalse(FilesBrowserChrome.isAt("Documents", in: app))
    XCTAssertFalse(app.textFields["files.search"].exists)
    capture(app, name: "light-spaces-from-folder-synthetic")
  }

  @MainActor
  func testFolderBreadcrumbJumpsToPersonalAndClearsSearch() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let documents = app.buttons["files.item.documents"]
    XCTAssertTrue(documents.waitForExistence(timeout: 10))
    documents.tap()

    let personal = app.buttons["files.breadcrumb.0"]
    XCTAssertTrue(personal.waitForExistence(timeout: 5))
    XCTAssertEqual(personal.label, "Personal")
    XCTAssertGreaterThanOrEqual(personal.frame.height, 44)
    XCTAssertEqual(app.staticTexts["files.breadcrumb.current"].label, "Documents")
    capture(app, name: "light-files-breadcrumb-synthetic")

    let search = try FilesToolbarNavigation.openFolderSearch(in: app)
    search.tap()
    search.typeText("No matching synthetic file")
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    personal.tap()

    XCTAssertTrue(FilesBrowserChrome.waitForLocation("Personal", in: app, timeout: 5))
    XCTAssertTrue(documents.waitForExistence(timeout: 5))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    XCTAssertFalse(search.exists)
    XCTAssertFalse(personal.exists)
    XCTAssertTrue(app.buttons["files.all-spaces"].exists)
  }

  @MainActor
  func testViewHistoryInlineChoicesCollapseBeforeChangingView() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let toggle = app.buttons["files.view-history"]
    let panel = app.scrollViews["files.view-history.actions"]
    let changeView = app.buttons["files.view-toggle"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    toggle.tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["files.recents"].exists)
    XCTAssertTrue(app.buttons["files.notifications"].exists)
    XCTAssertTrue(app.buttons["files.favorites"].exists)
    for _ in 0..<3 where !changeView.isHittable { panel.swipeUp() }
    XCTAssertTrue(changeView.isHittable)
    captureSyntheticState(app, name: "view-history-inline-before-change")
    changeView.tap()
    XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    XCTAssertEqual(changeView.value as? String, "Condensed list")
    changeView.tap()
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        !panel.exists && app.scrollViews["files.grid"].exists
      }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
    toggle.tap()
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    toggle.tap()
    let closed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: panel)
    XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
    XCTAssertTrue(app.scrollViews["files.grid"].exists)
  }

  @MainActor
  func testFolderQuickFilterSuspendsDuringNameSearch() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let type = app.buttons["files.filter.type"]
    let photo = app.staticTexts["Autumn in Kyoto.jpg"]
    let plan = app.staticTexts["Project plan.pdf"]
    XCTAssertTrue(type.waitForExistence(timeout: 10))
    type.tap()
    let pdf = app.buttons["files.filter.type.pdf"]
    assertOptionIsHittable(pdf, in: app, captureName: "folder-pdf-option-unavailable")
    pdf.tap()
    waitForTransition("Apply the PDF filter") {
      type.value as? String == "PDF" && plan.exists && !photo.exists
    }
    capture(app, name: "light-files-pdf-quick-filter-synthetic")

    let query = try FilesToolbarNavigation.openFolderSearch(in: app)
    query.tap()
    query.typeText("Autumn")
    waitForTransition("Suspend the PDF filter during search") {
      photo.exists && !plan.exists && !type.exists
    }
    query.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Autumn".count))
    waitForTransition("Restore the PDF filter after clearing search") {
      type.exists && type.value as? String == "PDF" && plan.exists && !photo.exists
    }
  }

  @MainActor
  func testFolderSortReversesSizeAndKeepsFoldersFirst() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let menu = app.buttons["files.folder-sort"]
    let size = app.buttons["files.folder-sort.size"]
    let folder = app.buttons["files.item.documents"]
    let photo = app.staticTexts["Autumn in Kyoto.jpg"]
    let notes = app.staticTexts["Meeting notes – November.txt"]
    XCTAssertTrue(menu.waitForExistence(timeout: 10))
    XCTAssertTrue(photo.exists)
    XCTAssertTrue(notes.exists)
    XCTAssertLessThan(photo.frame.minY, notes.frame.minY)

    menu.tap()
    assertOptionIsHittable(size, in: app, captureName: "folder-size-option-unavailable")
    size.tap()
    waitForTransition("Sort files from smallest to largest after folders") {
      !size.exists && Self.orderedVertically(folder, notes, photo)
    }

    menu.tap()
    assertOptionIsHittable(size, in: app, captureName: "folder-size-option-reopen-unavailable")
    size.tap()
    waitForTransition("Sort files from largest to smallest after folders") {
      !size.exists && Self.orderedVertically(folder, photo, notes)
    }
  }

  @MainActor
  func testTextCopyReviewRejectsOriginalNameAndRequiresSubmit() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-text-copy-review-test", "--ui-theme", "light"]
    app.launch()
    let open = app.buttons["text-copy-fixture.open"]
    let name = app.textFields["text-file-copy.name"]
    let submit = app.buttons["text-file-copy.submit"]
    let submission = app.staticTexts["text-copy-fixture.submission"]
    XCTAssertTrue(open.waitForExistence(timeout: 10))
    open.tap()
    XCTAssertTrue(name.waitForExistence(timeout: 5))
    name.tap()
    name.typeText("original")
    XCTAssertTrue(app.staticTexts["text-file-copy.invalid-name"].exists)
    XCTAssertFalse(submit.isEnabled)
    app.buttons["Cancel"].tap()
    XCTAssertTrue(open.waitForExistence(timeout: 5))
    XCTAssertFalse(submission.exists)

    open.tap()
    XCTAssertTrue(name.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Alex Morgan"].exists)
    name.tap()
    name.typeText("Meeting notes")
    let filename = app.staticTexts["text-file-copy.filename"]
    XCTAssertTrue(filename.waitForExistence(timeout: 5))
    XCTAssertEqual(filename.label, "Meeting notes.md")
    let keyboardDone = app.keyboards.buttons["Done"]
    if keyboardDone.exists { keyboardDone.tap() }
    capture(app, name: "text-copy-review-synthetic")
    XCTAssertTrue(submit.isEnabled)
    submit.tap()
    XCTAssertTrue(app.staticTexts["text-file-copy.status"].waitForExistence(timeout: 5))
    app.buttons["Close"].tap()
    XCTAssertTrue(submission.waitForExistence(timeout: 5))
    XCTAssertEqual(submission.label, "Meeting notes.md")
  }

  @MainActor
  func testNoteCopyReviewsChosenFolderAndOnlySubmitsAfterConfirmation() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-text-copy-review-test", "--ui-theme", "light"]
    app.launch()
    let open = app.buttons["note-folder-fixture.open"]
    XCTAssertTrue(open.waitForExistence(timeout: 10))
    open.tap()
    let choose = app.buttons["cloud-note-copy.choose-folder"]
    let documents = app.buttons["Documents"]
    let folderCancel = app.buttons["cloud-note-copy.cancel-folder"]
    let useFolder = app.buttons["cloud-note-copy.use-folder"]
    let name = app.textFields["cloud-note-copy.name"]
    let submission = app.staticTexts["note-folder-fixture.submission"]

    XCTAssertTrue(choose.waitForExistence(timeout: 5))
    choose.tap()
    XCTAssertTrue(documents.waitForExistence(timeout: 5))
    documents.tap()
    folderCancel.tap()
    XCTAssertTrue(choose.waitForExistence(timeout: 5))
    XCTAssertFalse(submission.exists)

    choose.tap()
    XCTAssertTrue(documents.waitForExistence(timeout: 5))
    documents.tap()
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: useFolder)
    waitForExpectations(timeout: 5)
    useFolder.tap()
    XCTAssertTrue(name.waitForExistence(timeout: 5))
    let reviewedFolder = app.staticTexts.containing(
      NSPredicate(format: "label CONTAINS %@", "Documents")
    ).firstMatch
    XCTAssertTrue(reviewedFolder.exists)
    XCTAssertFalse(submission.exists)
    name.tap()
    name.typeText("Meeting notes")
    let keyboardDone = app.keyboards.buttons["Done"]
    if keyboardDone.exists { keyboardDone.tap() }
    app.buttons["cloud-note-copy.submit"].tap()
    XCTAssertTrue(app.staticTexts["cloud-note-copy.status"].waitForExistence(timeout: 5))
    app.buttons["Close"].tap()
    XCTAssertTrue(submission.waitForExistence(timeout: 5))
    XCTAssertEqual(submission.label, "documents/Meeting notes.ocnote")
  }

  @MainActor
  func testFileOpeningPreferencesPersistSeparately() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    defer { app.terminate() }
    try openFileOpeningSettings(in: app)
    let text = app.buttons["settings.opening-files.text"]
    let pdf = app.buttons["settings.opening-files.pdf"]
    let images = app.buttons["settings.opening-files.images"]
    XCTAssertEqual(text.value as? String, "Preview")
    XCTAssertEqual(pdf.value as? String, "Preview")
    XCTAssertEqual(images.value as? String, "Preview")

    text.tap()
    let ask = app.buttons["settings.opening-files.option.ask"]
    assertOptionIsHittable(ask, in: app, captureName: "opening-ask-option-unavailable")
    ask.tap()
    waitForTransition("Apply the text opening preference") {
      text.value as? String == "Ask before sharing"
    }
    capture(app, name: "light-opening-files-preferences-synthetic")
    app.terminate()
    app.launch()
    try openFileOpeningSettings(in: app)

    XCTAssertEqual(text.value as? String, "Ask before sharing")
    XCTAssertEqual(pdf.value as? String, "Preview")
    XCTAssertEqual(images.value as? String, "Preview")
    text.tap()
    let preview = app.buttons["settings.opening-files.option.preview"]
    assertOptionIsHittable(preview, in: app, captureName: "opening-preview-option-unavailable")
    preview.tap()
    waitForTransition("Restore Preview for text files") { text.value as? String == "Preview" }
  }

  @MainActor
  private func assertOptionIsHittable(
    _ action: XCUIElement, in app: XCUIApplication, captureName: String
  ) {
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true"), object: action)
    let result = XCTWaiter.wait(for: [ready], timeout: 5)
    if result != .completed { captureSyntheticState(app, name: captureName) }
    XCTAssertEqual(result, .completed)
  }

  @MainActor
  private func waitForTransition(_ description: String, _ complete: @escaping () -> Bool) {
    let condition = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in complete() }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 5), .completed, description)
  }

  @MainActor
  private static func orderedVertically(
    _ first: XCUIElement, _ second: XCUIElement, _ third: XCUIElement
  ) -> Bool {
    guard first.exists, second.exists, third.exists else { return false }
    let frames = [first.frame, second.frame, third.frame]
    return frames.allSatisfy { !$0.isEmpty }
      && frames[0].minY < frames[1].minY && frames[1].minY < frames[2].minY
  }

  @MainActor
  func testFileOpeningChoiceRequiresExplicitAction() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-file-opening-choice-test", "--ui-theme", "light"]
    app.launch()
    defer { app.terminate() }
    let open = app.buttons["file-opening-fixture.open"]
    let receipt = app.staticTexts["file-opening-fixture.receipt"]
    XCTAssertTrue(open.waitForExistence(timeout: 10))
    open.tap()
    XCTAssertTrue(app.navigationBars["Open file"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
    XCTAssertFalse(receipt.exists)
    app.buttons["Cancel"].tap()
    XCTAssertTrue(open.waitForExistence(timeout: 5))
    XCTAssertFalse(receipt.exists)

    for (action, label) in [("Preview", "Preview selected"), ("Share a copy", "Share selected")] {
      open.tap()
      XCTAssertTrue(app.navigationBars["Open file"].waitForExistence(timeout: 5))
      XCTAssertFalse(receipt.exists)
      app.buttons[action].tap()
      XCTAssertTrue(receipt.waitForExistence(timeout: 5))
      XCTAssertEqual(receipt.label, label)
    }
  }

  @MainActor
  private func openFileOpeningSettings(in app: XCUIApplication) throws {
    try NavigationJourney.open("settings", in: app)
    let settings = app.collectionViews["screen.settings"]
    let destination = app.buttons["settings.opening-files-link"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    for _ in 0..<3 where !destination.isHittable {
      settings.swipeUp()
    }
    XCTAssertTrue(destination.isHittable)
    destination.tap()
    XCTAssertTrue(app.navigationBars["Opening files"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testTabsAndSearchWithSyntheticFiles() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["Autumn in Kyoto.jpg"].exists)
    capture(app, name: "light-files-synthetic")

    let search = try FilesToolbarNavigation.openFolderSearch(in: app)
    XCTAssertTrue(search.exists)
    search.tap()
    search.typeText("Project plan")
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
    XCTAssertFalse(app.staticTexts["Autumn in Kyoto.jpg"].exists)
    capture(app, name: "light-search-synthetic")
    let unmatchedSuffix = " unavailable"
    search.typeText(unmatchedSuffix)
    XCTAssertTrue(app.staticTexts["No matching files"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.textFields.matching(identifier: "files.search").count, 1)
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    capture(app, name: "light-search-empty-synthetic")
    // Keep editing without another tap across the last-match/empty transition.
    search.typeText(
      String(repeating: XCUIKeyboardKey.delete.rawValue, count: unmatchedSuffix.count))
    XCTAssertEqual(search.value as? String, "Project plan")
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 5))
    search.typeText("\n")
    let keyboardDismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
    XCTAssertEqual(XCTWaiter.wait(for: [keyboardDismissed], timeout: 5), .completed)
    // Clear the filter before checking the separate tab destinations.
    app.buttons["Clear search"].tap()
    try NavigationJourney.open("offline", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.offline"].waitForExistence(timeout: 5))
    capture(app, name: "light-offline-synthetic")
    try NavigationJourney.open("transfers", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.transfers"].waitForExistence(timeout: 5))
    capture(app, name: "light-transfers-synthetic")
    try NavigationJourney.open("settings", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
    capture(app, name: "light-settings-synthetic")
    try auditSynthetic(app)
  }

  @MainActor
  func testAccountSearchExplainsSampleBoundaryAndCloses() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    app.buttons["files.search-account"].tap()
    let query = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ AND (elementType == %d OR elementType == %d)",
        "search.account.query", XCUIElement.ElementType.textField.rawValue,
        XCUIElement.ElementType.textView.rawValue)
    ).firstMatch
    XCTAssertTrue(query.waitForExistence(timeout: 5))
    query.tap()
    query.typeText("Project plan\n")
    XCTAssertTrue(
      app.staticTexts["These are sample files. Account-wide search needs a connected server."]
        .waitForExistence(timeout: 5))
    XCTAssertEqual(query.value as? String, "Project plan")
    let keyboardDismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
    XCTAssertEqual(XCTWaiter.wait(for: [keyboardDismissed], timeout: 5), .completed)
    capture(app, name: "light-account-search-sample-boundary")
    app.buttons["search.account.close"].tap()
    XCTAssertTrue(app.buttons["files.item.project-plan"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testRenameFormEditsAndCancelsWithoutChangingSyntheticItem() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let original = app.buttons["files.item.project-plan"]
    XCTAssertTrue(original.waitForExistence(timeout: 10))
    original.press(forDuration: 1)
    let rename = app.buttons["Rename"]
    XCTAssertTrue(rename.waitForExistence(timeout: 5))
    rename.tap()

    let name = app.textFields["rename.name"]
    XCTAssertTrue(name.waitForExistence(timeout: 5))
    XCTAssertEqual(name.value as? String, "Project plan.pdf")
    name.tap()
    name.typeText(" draft")
    XCTAssertTrue((name.value as? String)?.contains(" draft") == true)
    XCTAssertFalse(app.buttons["rename.submit"].isEnabled)
    capture(app, name: "light-rename-edited-synthetic")

    app.buttons["rename.cancel"].tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: name)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(original.exists)
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
  }

  @MainActor
  func testCopyAndMoveFormsCancelWithoutChangingSyntheticSource() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let original = app.buttons["files.item.project-plan"]
    for action in ["Copy", "Move"] {
      XCTAssertTrue(original.waitForExistence(timeout: 10))
      original.press(forDuration: 1)
      let menu = app.buttons[action]
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      menu.tap()
      let name = app.textFields["relocation.name"]
      XCTAssertTrue(name.waitForExistence(timeout: 5))
      XCTAssertEqual(name.value as? String, "Project plan.pdf")
      XCTAssertTrue(app.descendants(matching: .any)["relocation.destination"].exists)
      XCTAssertFalse(app.buttons["relocation.submit"].isEnabled)
      name.tap()
      name.typeText(" revised")
      XCTAssertTrue((name.value as? String)?.contains(" revised") == true)
      capture(app, name: "light-\(action.lowercased())-confirmation-synthetic")
      app.buttons["relocation.cancel"].tap()
      let dismissed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == false"), object: name)
      XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
      XCTAssertTrue(original.exists)
      XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
    }
  }

  @MainActor
  func testUploadPickerOpensCancelsAndReopensWithoutSelectingAFile() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "light", "--ui-upload-picker-test",
      "--ui-lock-window-diagnostics",
    ]
    app.launch()
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
    // Add stays directly available; no native overflow menu is required.
    let add = app.buttons["files.add"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertTrue(add.isHittable)
    XCTAssertTrue(add.isEnabled)
    XCTAssertTrue(app.buttons["files.search-account"].isHittable)
    XCTAssertTrue(app.buttons["files.view-history"].isHittable)
    add.tap()
    let addPanel = app.scrollViews["files.add.actions"]
    XCTAssertTrue(addPanel.waitForExistence(timeout: 5))
    if app.descendants(matching: .any)["navigation.dock"].exists {
      XCTAssertTrue(addPanel.staticTexts["Add to: Personal"].exists)
      XCTAssertLessThanOrEqual(addPanel.frame.maxY, add.frame.minY)
      XCTAssertGreaterThan(addPanel.frame.minX, app.frame.minX + 8)
      XCTAssertTrue(add.isSelected)
    }
    let upload = addPanel.buttons["files.add.upload"]
    assertOptionIsHittable(upload, in: app, captureName: "upload-add-action-unavailable")
    upload.tap()
    let choose = app.buttons["upload.choose"]
    let openedUpload = choose.waitForExistence(timeout: 5)
    if !openedUpload { captureSyntheticState(app, name: "upload-form-unavailable") }
    XCTAssertTrue(openedUpload)
    XCTAssertFalse(addPanel.exists)
    XCTAssertTrue(choose.isEnabled)
    XCTAssertFalse(app.buttons["upload.submit"].isEnabled)

    for _ in 0..<2 {
      choose.tap()
      // Use the actual system picker, without selecting, injecting or capturing files.
      // Exclude the confirmation's Cancel control so this cannot cancel the form.
      let cancel = app.buttons.matching(
        NSPredicate(
          format: "label == %@ AND identifier != %@", "Cancel", "upload.cancel")
      ).firstMatch
      let presented = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == true AND hittable == true"), object: cancel)
      // The retained iOS 18 first-presentation recording shows native Cancel only
      // near the former deadline. Wait for the same real control; never retry taps.
      XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: 30), .completed)
      XCTAssertFalse(choose.isHittable)
      cancel.tap()
      let returned = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == true AND hittable == true AND enabled == true"),
        object: choose)
      XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 5), .completed)
      XCTAssertFalse(app.buttons["upload.submit"].isEnabled)
    }

    app.buttons["upload.cancel"].tap()
    let dismissed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: choose)
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
  }

  @MainActor
  func testFileAccessibility() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
    try auditSynthetic(app)
  }

  @MainActor
  func testStormTransferSummaryKeepsFilesReachable() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-storm-transfers-test"]
    app.launch()
    let summary = app.descendants(matching: .any)["files.active-transfer-summary"]
    let file = app.buttons["files.item.project-plan"]
    let folder = app.buttons["files.item.documents"]
    let list = app.collectionViews["files.list"]
    let collapsedSearch = app.buttons["files.search.toggle"]
    let search = collapsedSearch.exists ? collapsedSearch : app.textFields["files.search"]
    let present = summary.waitForExistence(timeout: 10)
    captureSyntheticState(app, name: "storm-transfer-summary-initial")
    XCTAssertTrue(present)
    XCTAssertEqual(summary.label, "Downloading")
    XCTAssertEqual(summary.value as? String, "25%")
    XCTAssertTrue(search.isHittable)
    XCTAssertTrue(folder.isHittable)
    XCTAssertLessThanOrEqual(folder.frame.minY - search.frame.maxY, 100)
    XCTAssertLessThanOrEqual(folder.frame.maxY, summary.frame.minY)
    revealFile(file, in: list, app: app, above: summary)
    let openTransfers = app.buttons["files.open-transfers"]
    XCTAssertFalse(openTransfers.exists)
    capture(app, name: "storm-dark-files-active-transfer-synthetic")

    summary.tap()
    XCTAssertTrue(openTransfers.waitForExistence(timeout: 5))
    XCTAssertFalse(app.navigationBars["Transfers"].exists)
    XCTAssertEqual(summary.value as? String, "25%")
    XCTAssertFalse(summary.label.contains("Project plan.pdf"))
    XCTAssertFalse(summary.label.contains("Autumn in Kyoto.jpg"))
    revealFile(file, in: list, app: app, above: summary)
    XCTAssertFalse(openTransfers.frame.intersects(file.frame))
    capture(app, name: "storm-dark-files-active-transfer-expanded-synthetic")

    summary.tap()
    let collapsed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: openTransfers)
    XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 5), .completed)
    revealFile(file, in: list, app: app, above: summary)

    if app.descendants(matching: .any)["navigation.dock"].exists {
      try NavigationJourney.open("shares", in: app)
      XCTAssertTrue(app.navigationBars["Shares"].waitForExistence(timeout: 5))
      XCTAssertTrue(summary.isHittable)
      XCTAssertEqual(summary.value as? String, "25%")
      XCTAssertLessThanOrEqual(summary.frame.maxY, NavigationObstructions.bottomFrame(in: app).minY)
      capture(app, name: "storm-dark-shares-active-transfer-synthetic")
    }
    summary.tap()
    XCTAssertTrue(openTransfers.waitForExistence(timeout: 5))
    XCTAssertTrue(openTransfers.isHittable)
    openTransfers.tap()
    XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 5))
    XCTAssertFalse(summary.exists)
    let transfers = app.descendants(matching: .any)["screen.transfers"]
    XCTAssertTrue(transfers.staticTexts["Project plan.pdf"].waitForExistence(timeout: 5))
    XCTAssertFalse(transfers.staticTexts["Autumn in Kyoto.jpg"].exists)
  }

  @MainActor
  func testTranslucentDockUnderlapKeepsSyntheticFilesAndTransfersReachable() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-theme", "dark", "--ui-storm-transfers-test",
      "--ui-dock-underlap-test", "-compactDockAppearance", "glass",
    ]
    app.launch()
    try NavigationJourney.requirePinned("personal", in: app)

    let list = app.collectionViews["files.list"]
    let dock = app.descendants(matching: .any)["navigation.dock"]
    let summary = app.descendants(matching: .any)["files.active-transfer-summary"]
    XCTAssertTrue(list.waitForExistence(timeout: 10))
    XCTAssertTrue(dock.waitForExistence(timeout: 5))
    XCTAssertTrue(summary.waitForExistence(timeout: 5))
    XCTAssertEqual(summary.label, "Downloading")
    XCTAssertEqual(summary.value as? String, "25%")
    XCTAssertTrue(summary.isHittable)

    let initialList = list.frame
    let initialDock = dock.frame
    captureDockUnderlapGeometry(
      app, name: "dock-underlap-initial",
      list: initialList, dock: initialDock, summary: summary.frame, row: nil)
    captureSyntheticState(app, name: "dock-underlap-initial-glass")
    XCTAssertTrue(
      initialList.intersects(initialDock),
      "The Files scroll viewport must extend under the dock.")
    XCTAssertGreaterThan(initialList.maxY, initialDock.minY)

    let syntheticFiles = list.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "files.item.dock-underlap-"))
    var coveredRow: (element: XCUIElement, frame: CGRect)?
    for attempt in 0..<5 where coveredRow == nil {
      let bar = dock.frame
      let viewport = list.frame
      let coveredBand = CGRect(
        x: viewport.minX, y: bar.minY, width: viewport.width, height: bar.height)
      coveredRow =
        syntheticFiles.allElementsBoundByIndex.compactMap { candidate -> (XCUIElement, CGRect)? in
          guard candidate.exists else { return nil }
          let frame = candidate.frame
          guard !frame.isEmpty, viewport.contains(frame), coveredBand.contains(frame)
          else { return nil }
          return (candidate, frame)
        }.first
      if coveredRow == nil, attempt < 4 {
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.45))
        let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.41))
        start.press(forDuration: 0.05, thenDragTo: end)
      }
    }
    guard let coveredRow else {
      captureSyntheticState(app, name: "dock-underlap-covered-row-missing")
      XCTFail("No synthetic file row was found wholly beneath the dock.")
      return
    }
    captureDockUnderlapGeometry(
      app, name: "dock-underlap-covered-row",
      list: list.frame, dock: dock.frame, summary: summary.frame, row: coveredRow.frame)
    captureSyntheticState(app, name: "dock-underlap-covered-row")
    XCTAssertFalse(
      coveredRow.element.isHittable, "A row fully covered by the dock must not be hittable.")

    let last = app.buttons["files.item.dock-underlap-23"]
    for _ in 0..<8 where !last.exists || !last.isHittable || last.frame.maxY > summary.frame.minY {
      list.swipeUp()
    }
    XCTAssertTrue(last.exists)
    XCTAssertTrue(last.isHittable, "The final synthetic row must remain reachable by scrolling.")
    XCTAssertTrue(
      list.frame.contains(last.frame), "The final row must be fully inside the list viewport.")
    XCTAssertLessThanOrEqual(last.frame.maxY, summary.frame.minY)
    XCTAssertLessThanOrEqual(last.frame.maxY, dock.frame.minY)
    XCTAssertTrue(summary.isHittable)
    captureDockUnderlapGeometry(
      app, name: "dock-underlap-final-row",
      list: list.frame, dock: dock.frame, summary: summary.frame, row: last.frame)
    captureSyntheticState(app, name: "dock-underlap-final-row-reachable")

    summary.tap()
    let openTransfers = app.buttons["files.open-transfers"]
    XCTAssertTrue(openTransfers.waitForExistence(timeout: 5))
    XCTAssertTrue(openTransfers.isHittable)
    openTransfers.tap()
    XCTAssertTrue(app.navigationBars["Transfers"].waitForExistence(timeout: 5))
    XCTAssertFalse(summary.exists)
    let transfers = app.descendants(matching: .any)["screen.transfers"]
    XCTAssertTrue(transfers.staticTexts["Project plan.pdf"].waitForExistence(timeout: 5))
    let personal = app.buttons["navigation.personal"]
    XCTAssertTrue(personal.isHittable)
    personal.tap()
    XCTAssertTrue(summary.waitForExistence(timeout: 5))
    XCTAssertEqual(summary.value as? String, "25%")
    XCTAssertTrue(app.collectionViews["files.list"].waitForExistence(timeout: 5))
  }

  @MainActor
  private func captureDockUnderlapGeometry(
    _ app: XCUIApplication, name: String, list: CGRect, dock: CGRect, summary: CGRect,
    row: CGRect?
  ) {
    let attachment = XCTAttachment(
      string: """
        launch arguments=\(app.launchArguments.joined(separator: " "))
        list viewport=\(list)
        dock=\(dock)
        transfer summary=\(summary)
        tested row=\(String(describing: row))
        list intersects dock=\(list.intersects(dock))
        """)
    attachment.name = "\(name)-geometry-synthetic"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  private func revealFile(
    _ file: XCUIElement, in list: XCUIElement, app: XCUIApplication, above summary: XCUIElement
  ) {
    XCTAssertTrue(list.exists)
    let reachable = FilesReachability.reveal(file, in: list, app: app, above: summary)
    if !reachable { captureSyntheticState(app, name: "file-unreachable-above-transfer-summary") }
    XCTAssertTrue(reachable)
    XCTAssertTrue(summary.isHittable)
    XCTAssertTrue(file.isHittable)
    XCTAssertLessThanOrEqual(file.frame.maxY, summary.frame.minY)
  }

  @MainActor
  func testStormFileRowDividersCanBeHidden() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "dark")
    let usesCompactDock = app.descendants(matching: .any)["navigation.dock"].exists
    let plan = app.buttons["files.item.project-plan"]
    XCTAssertTrue(plan.waitForExistence(timeout: 10))
    capture(app, name: "storm-dark-files-dividers-on-synthetic")

    try NavigationJourney.open("settings", in: app)
    let settings = app.collectionViews["screen.settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    let appearance = app.buttons["settings.appearance-link"]
    for _ in 0..<3 where !appearance.isHittable { settings.swipeUp() }
    XCTAssertTrue(appearance.isHittable)
    appearance.tap()
    let appearanceForm = app.collectionViews["screen.appearance"]
    XCTAssertTrue(appearanceForm.waitForExistence(timeout: 5))
    let dividers = app.switches["settings.file-row-dividers"]
    for _ in 0..<6 where !dividers.isHittable { appearanceForm.swipeUp() }
    XCTAssertTrue(dividers.waitForExistence(timeout: 5))
    XCTAssertTrue(dividers.isHittable)
    XCTAssertEqual(dividers.value as? String, "1")
    captureSyntheticState(app, name: "storm-divider-switch-before-disable")
    tapStormDividerSwitch(dividers, expected: "0", in: app)
    let backToSettings = app.navigationBars["Appearance"].buttons["Settings"]
    XCTAssertTrue(backToSettings.waitForExistence(timeout: 5))
    XCTAssertTrue(backToSettings.isHittable)
    backToSettings.tap()
    if usesCompactDock {
      let closeSettings = app.buttons["settings.close"]
      XCTAssertTrue(closeSettings.waitForExistence(timeout: 5))
      XCTAssertTrue(closeSettings.isHittable)
      closeSettings.tap()
    }
    try NavigationJourney.open("personal", in: app)
    XCTAssertTrue(plan.waitForExistence(timeout: 5))
    capture(app, name: "storm-dark-files-dividers-off-synthetic")
    try NavigationJourney.open("settings", in: app)
    if !appearanceForm.exists {
      XCTAssertTrue(settings.waitForExistence(timeout: 5))
      for _ in 0..<3 where !appearance.isHittable { settings.swipeUp() }
      XCTAssertTrue(appearance.isHittable)
      appearance.tap()
    }
    XCTAssertTrue(appearanceForm.waitForExistence(timeout: 5))
    for _ in 0..<6 where !dividers.isHittable { appearanceForm.swipeUp() }
    XCTAssertTrue(dividers.isHittable)
    XCTAssertEqual(dividers.value as? String, "0")
    tapStormDividerSwitch(dividers, expected: "1", in: app)
  }

  @MainActor
  private func tapStormDividerSwitch(
    _ control: XCUIElement, expected: String, in app: XCUIApplication
  ) {
    XCTAssertTrue(control.isHittable)
    // SwiftUI can report the whole row as the switch element. Tap the trailing switch itself.
    control.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", expected), object: control)
    let outcome = XCTWaiter.wait(for: [changed], timeout: 5)
    if outcome != .completed {
      captureSyntheticState(app, name: "storm-divider-switch-state-unverified")
    }
    XCTAssertEqual(outcome, .completed)
    XCTAssertEqual(control.value as? String, expected)
  }

  @MainActor
  func testDarkThemeCaptures() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "dark")
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
    capture(app, name: "dark-files-synthetic")
    try NavigationJourney.open("settings", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
    capture(app, name: "dark-settings-synthetic")
  }

  @MainActor
  func testAccessibilityTextRemainsNavigable() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let fileList = app.collectionViews["files.list"]
    XCTAssertTrue(fileList.waitForExistence(timeout: 10))
    capture(app, name: "light-accessibility-text-files-top-synthetic")
    let plan = app.buttons["files.item.project-plan"]
    // Large text makes the ordinary list scroll; verify the same item remains reachable.
    for _ in 0..<5 {
      if plan.exists && plan.isHittable { break }
      fileList.swipeUp()
    }
    XCTAssertTrue(plan.exists && plan.isHittable)
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].exists)
    capture(app, name: "light-accessibility-text-files-synthetic")
    try auditSynthetic(app)
    try NavigationJourney.open("settings", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
    capture(app, name: "light-accessibility-text-settings-synthetic")
  }

  @MainActor
  private func launchFixture(theme: String) throws -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", theme]
    app.launch()
    try NavigationJourney.requirePinned("personal", in: app)
    captureSyntheticState(app, name: "\(theme)-fixture-launch")
    return app
  }

  @MainActor
  private func captureSyntheticState(_ app: XCUIApplication, name: String) {
    XCTAssertTrue(app.launchArguments.contains("--ui-testing"))
    capture(app, name: "\(name)-synthetic")
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "\(name)-hierarchy-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
  }

  @MainActor
  private func auditSynthetic(_ app: XCUIApplication) throws {
    // Detailed element output is restricted to the explicitly synthetic fixture process.
    XCTAssertTrue(app.launchArguments.contains("--ui-testing"))
    let previousFailureBehavior = continueAfterFailure
    continueAfterFailure = true
    defer { continueAfterFailure = previousFailureBehavior }
    var capturedIssue = false
    try app.performAccessibilityAudit(for: .all) { issue in
      let element = issue.element
      let details = """
        Synthetic UI accessibility audit
        Type: \(issue.auditType)
        Summary: \(issue.compactDescription)
        Details: \(issue.detailedDescription)
        Element identifier: \(element?.identifier ?? "none")
        Element label: \(element?.label ?? "none")
        Element frame: \(String(describing: element?.frame))
        """
      let attachment = XCTAttachment(string: details)
      attachment.name = "synthetic-accessibility-issue"
      attachment.lifetime = .keepAlways
      self.add(attachment)
      if !capturedIssue {
        capturedIssue = true
        self.captureSyntheticState(app, name: "accessibility-issue")
      }
      // False leaves every detected issue as a test failure.
      return false
    }
  }

  @MainActor
  private func capture(_ app: XCUIApplication, name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
