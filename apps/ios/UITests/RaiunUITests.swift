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
    let personal = app.buttons["files.location.personal"]
    XCTAssertTrue(personal.waitForExistence(timeout: 5))
    XCTAssertFalse(FilesBrowserChrome.isAt("Documents", in: app))
    XCTAssertFalse(app.textFields["files.search"].exists)
    capture(app, name: "light-spaces-from-folder-synthetic")

    if FilesBrowserChrome.isCompact(in: app) {
      XCTAssertFalse(app.staticTexts["Alex Morgan"].exists)
      XCTAssertTrue(personal.isHittable)
      XCTAssertGreaterThanOrEqual(personal.frame.width, 44)
      XCTAssertGreaterThanOrEqual(personal.frame.height, 44)
      XCTAssertFalse(app.buttons["files.view-history"].exists)
      XCTAssertFalse(app.buttons["files.view-toggle"].exists)
      personal.tap()
      XCTAssertTrue(FilesBrowserChrome.waitForLocation("Personal", in: app, timeout: 5))
      XCTAssertTrue(app.buttons["files.view-toggle"].isHittable)
      XCTAssertTrue(app.buttons["files.item.project-plan"].exists)
      app.buttons["files.account-menu"].tap()
      XCTAssertTrue(app.navigationBars["Accounts"].waitForExistence(timeout: 5))
      let account = app.staticTexts["settings.account.display-name"]
      XCTAssertTrue(account.waitForExistence(timeout: 5))
      XCTAssertEqual(account.label, "Alex Morgan")
    } else {
      XCTAssertTrue(app.staticTexts["Alex Morgan"].exists)
    }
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
    defer { app.terminate() }
    let type = app.buttons["files.filter.type"]
    let photo = app.staticTexts["Autumn in Kyoto.jpg"]
    let plan = app.staticTexts["Project plan.pdf"]
    // Each accessibility query can take several seconds on the SE. Wait on
    // the changing element itself, then verify the whole filtered state.
    let selectedPDF = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND value == %@", "files.filter.type", "PDF")
    ).firstMatch
    @MainActor func assertPDFOnly(file: StaticString = #filePath, line: UInt = #line) {
      XCTAssertTrue(selectedPDF.waitForExistence(timeout: 15), file: file, line: line)
      XCTAssertEqual(type.value as? String, "PDF", file: file, line: line)
      XCTAssertTrue(plan.waitForExistence(timeout: 10), file: file, line: line)
      XCTAssertTrue(photo.waitForNonExistence(timeout: 10), file: file, line: line)
    }
    XCTAssertTrue(type.waitForExistence(timeout: 10))
    type.tap()
    let pdf = app.buttons["files.filter.type.pdf"]
    assertOptionIsHittable(pdf, in: app, captureName: "folder-pdf-option-unavailable")
    pdf.tap()
    assertPDFOnly()
    capture(app, name: "light-files-pdf-quick-filter-synthetic")

    let query = try FilesToolbarNavigation.openFolderSearch(in: app)
    query.tap()
    query.typeText("Autumn")
    XCTAssertTrue(photo.waitForExistence(timeout: 15))
    XCTAssertTrue(plan.waitForNonExistence(timeout: 10))
    XCTAssertTrue(type.waitForNonExistence(timeout: 10))
    query.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Autumn".count))
    assertPDFOnly()
    capture(app, name: "light-files-restored-pdf-filter-synthetic")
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
    let usesCompactDock = app.descendants(matching: .any)["navigation.dock"].exists
    try NavigationJourney.open("settings", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
    if usesCompactDock {
      XCTAssertFalse(app.descendants(matching: .any)["screen.transfers"].exists)
    }
    capture(app, name: "light-settings-synthetic")
    if usesCompactDock {
      app.buttons["settings.close"].tap()
      XCTAssertTrue(
        app.descendants(matching: .any)["screen.transfers"].waitForExistence(timeout: 5))
    }
  }

  @MainActor
  func testSettingsTopAccessibilityWithSyntheticFiles() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    try NavigationJourney.open("settings", in: app)
    XCTAssertTrue(app.descendants(matching: .any)["screen.settings"].waitForExistence(timeout: 5))
    captureSyntheticState(app, name: "settings-top-before-audit")
    try auditSynthetic(app)
  }

  @MainActor
  func testSearchScopeRetainsQueryAndStartsLocally() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    app.buttons["files.search.toggle"].tap()
    let local = app.textFields["files.search"]
    XCTAssertTrue(local.waitForExistence(timeout: 5))
    local.tap()
    local.typeText("Project")
    XCTAssertFalse(app.textFields["search.account.query"].exists)
    app.buttons["files.search-account"].tap()
    let remote = app.textFields["search.account.query"]
    XCTAssertTrue(remote.waitForExistence(timeout: 5))
    XCTAssertEqual(remote.value as? String, "Project")
    remote.tap()
    remote.typeText(" plan")
    app.buttons["search.folder.scope"].firstMatch.tap()
    XCTAssertTrue(local.waitForExistence(timeout: 5))
    XCTAssertEqual(local.value as? String, "Project plan")
    XCTAssertFalse(remote.exists)
  }

  @MainActor
  func testAccountSearchExplainsSampleBoundaryAndCloses() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    let compact = FilesBrowserChrome.isCompact(in: app)
    XCTAssertFalse(app.buttons["files.search-account"].exists)
    app.buttons["files.search.toggle"].tap()
    XCTAssertEqual(app.buttons.matching(identifier: "files.search-account").count, 1)
    app.buttons["files.search-account"].tap()
    let query = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ AND (elementType == %d OR elementType == %d)",
        "search.account.query", XCUIElement.ElementType.textField.rawValue,
        XCUIElement.ElementType.textView.rawValue)
    ).firstMatch
    XCTAssertTrue(query.waitForExistence(timeout: 5))
    if compact {
      XCTAssertTrue(app.descendants(matching: .any)["files.top-search-bar"].exists)
      XCTAssertFalse(app.navigationBars["Search"].exists)
    }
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
    // This journey starts the remote Files service and exercises two distinct
    // presentations. The SE runner can spend over 30s starting Files alone.
    executionTimeAllowance = 240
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
    if !app.textFields["files.search"].exists {
      XCTAssertTrue(app.buttons["files.search.toggle"].isHittable)
    } else {
      XCTAssertTrue(app.buttons["files.search-account"].isHittable)
    }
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
    if !openedUpload { captureUploadState(app, name: "upload-form-unavailable") }
    XCTAssertTrue(openedUpload)
    XCTAssertFalse(addPanel.exists)
    XCTAssertTrue(choose.isEnabled)
    XCTAssertFalse(app.buttons["upload.submit"].isEnabled)

    for _ in 0..<2 {
      choose.tap()
      let documentPicker = app.descendants(matching: .any)["upload.document-picker"]
      // Search the presented picker instead of the app's covered navigation bars.
      let controls = documentPicker.buttons.matching(NSPredicate(format: "label == %@", "Cancel"))
      let cancel = controls.firstMatch
      let presented = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == true AND enabled == true"), object: cancel)
      let cancelResult = XCTWaiter.wait(for: [presented], timeout: 60)
      guard cancelResult == .completed, controls.count == 1, !choose.isHittable else {
        let name =
          documentPicker.exists
          ? "upload-picker-dismiss-control-unavailable" : "upload-picker-not-confirmed"
        captureUploadState(app, name: name)
        return XCTFail("A unique native picker dismissal control was not confirmed.")
      }
      if cancel.isHittable {
        cancel.tap()
      } else {
        // The remote Files view can expose a visible button inside a separate hit-test tree.
        let frame = cancel.frame
        let screen = app.frame
        guard !frame.isEmpty, documentPicker.frame.contains(frame), screen.contains(frame),
          documentPicker.buttons["Browse"].exists
        else {
          captureUploadState(app, name: "upload-picker-dismiss-control-unavailable")
          return XCTFail("The native picker dismissal control was outside the picker.")
        }
        app.coordinate(withNormalizedOffset: .zero)
          .withOffset(CGVector(dx: frame.midX - screen.minX, dy: frame.midY - screen.minY))
          .tap()
      }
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
    let originalFile = app.buttons["files.item.project-plan"]
    let returnedToFiles = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true"),
      object: originalFile)
    let returnResult = XCTWaiter.wait(for: [returnedToFiles], timeout: 5)
    if returnResult != .completed {
      captureUploadState(app, name: "upload-review-return-unavailable")
    }
    XCTAssertEqual(returnResult, .completed)
  }

  @MainActor
  private func captureUploadState(_ app: XCUIApplication, name: String) {
    XCTAssertTrue(app.launchArguments.contains("--ui-upload-picker-test"))
    let state = app.state
    let report = XCTAttachment(string: "App state after \(name): \(state.rawValue)")
    report.name = "\(name)-app-state"
    report.lifetime = .keepAlways
    add(report)
    if state == .runningForeground && app.exists {
      captureSyntheticState(app, name: name)
    }
  }

  @MainActor
  func testFileAccessibility() throws {
    continueAfterFailure = false
    let app = try launchFixture(theme: "light")
    XCTAssertTrue(app.staticTexts["Project plan.pdf"].waitForExistence(timeout: 10))
    try auditSynthetic(app)
  }

  @MainActor
  func testStormTransferSummaryCoordinateTapDiagnostic() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-storm-transfers-test"]
    app.launch()
    defer { app.terminate() }

    let matches = app.buttons.matching(identifier: "files.active-transfer-summary")
    XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 10))
    XCTAssertEqual(
      matches.count, 1, "Expected one synthetic summary button.")
    let summary = matches.firstMatch
    let dock = app.descendants(matching: .any)["navigation.dock"]
    let searchBar = app.descendants(matching: .any)["files.top-search-bar"]
    let browseToolbar = app.descendants(matching: .any)["files.browse-toolbar"]
    let list = app.collectionViews["files.list"]
    let screen = app.frame
    let summaryFrame = summary.frame
    let dockFrame = dock.frame
    let searchFrame = searchBar.frame
    let toolbarFrame = browseToolbar.frame
    let reportedHittable = summary.isHittable

    XCTAssertTrue(dock.exists && !dockFrame.isEmpty, "Dock geometry required.")
    XCTAssertTrue(searchBar.exists && !searchFrame.isEmpty, "Search geometry required.")
    XCTAssertTrue(
      browseToolbar.exists && !toolbarFrame.isEmpty, "Toolbar geometry required.")
    XCTAssertTrue(list.exists, "Synthetic Files list required.")
    XCTAssertFalse(summaryFrame.isEmpty)
    XCTAssertTrue(screen.contains(summaryFrame), "Summary must be on-screen.")
    XCTAssertFalse(summaryFrame.intersects(dockFrame), "Summary must clear dock.")
    XCTAssertFalse(
      summaryFrame.intersects(searchFrame), "Summary must clear search.")
    XCTAssertFalse(
      summaryFrame.intersects(toolbarFrame), "Summary must clear toolbar.")
    XCTAssertEqual(summary.label, "Downloading")
    XCTAssertEqual(summary.value as? String, "25%")

    let diagnostic = """
      Synthetic transfer-summary touch diagnostic
      Summary frame: \(summaryFrame)
      Screen frame: \(screen)
      Dock frame: \(dockFrame)
      Files search frame: \(searchFrame)
      Files toolbar frame: \(toolbarFrame)
      Summary isHittable before coordinate tap: \(reportedHittable)
      """
    let attachment = XCTAttachment(string: diagnostic)
    attachment.name = "storm-transfer-summary-direct-touch-geometry-synthetic"
    attachment.lifetime = .keepAlways
    add(attachment)
    capture(app, name: "storm-transfer-summary-direct-touch-before-synthetic")
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.name = "storm-transfer-summary-direct-touch-hierarchy-synthetic"
    hierarchy.lifetime = .keepAlways
    add(hierarchy)

    let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
    origin.withOffset(
      CGVector(dx: summaryFrame.midX - screen.minX, dy: summaryFrame.midY - screen.minY)
    ).tap()

    let openTransfers = app.buttons.matching(identifier: "files.open-transfers")
    XCTAssertTrue(openTransfers.firstMatch.waitForExistence(timeout: 5))
    XCTAssertEqual(openTransfers.count, 1, "Expected one expanded action.")
    XCTAssertTrue(openTransfers.firstMatch.isHittable)
    XCTAssertFalse(app.navigationBars["Transfers"].exists, "Expansion must keep the Files route.")
    XCTAssertTrue(list.exists)
    XCTAssertTrue(searchBar.exists)
    XCTAssertTrue(browseToolbar.exists)
    XCTAssertEqual(summary.value as? String, "25%")
  }

  @MainActor
  func testStormTransferSummaryKeepsFilesReachable() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark", "--ui-storm-transfers-test"]
    app.launch()
    let summary = app.buttons["files.active-transfer-summary"]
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

    tapTransferSummary(summary, in: app)
    XCTAssertTrue(openTransfers.waitForExistence(timeout: 5))
    XCTAssertFalse(app.navigationBars["Transfers"].exists)
    XCTAssertEqual(summary.value as? String, "25%")
    XCTAssertFalse(summary.label.contains("Project plan.pdf"))
    XCTAssertFalse(summary.label.contains("Autumn in Kyoto.jpg"))
    revealFile(file, in: list, app: app, above: summary)
    XCTAssertFalse(openTransfers.frame.intersects(file.frame))
    capture(app, name: "storm-dark-files-active-transfer-expanded-synthetic")

    tapTransferSummary(summary, in: app)
    let collapsed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: openTransfers)
    XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 5), .completed)
    revealFile(file, in: list, app: app, above: summary)

    if app.descendants(matching: .any)["navigation.dock"].exists {
      try NavigationJourney.open("shares", in: app)
      XCTAssertTrue(app.navigationBars["Shares"].waitForExistence(timeout: 5))
      assertTransferSummaryIsVisible(summary, in: app)
      XCTAssertEqual(summary.value as? String, "25%")
      XCTAssertLessThanOrEqual(summary.frame.maxY, NavigationObstructions.bottomFrame(in: app).minY)
      capture(app, name: "storm-dark-shares-active-transfer-synthetic")
    }
    tapTransferSummary(summary, in: app)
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
  private func revealFile(
    _ file: XCUIElement, in list: XCUIElement, app: XCUIApplication, above summary: XCUIElement
  ) {
    XCTAssertTrue(list.exists)
    let reachable = FilesReachability.reveal(file, in: list, app: app, above: summary)
    if !reachable { captureSyntheticState(app, name: "file-unreachable-above-transfer-summary") }
    XCTAssertTrue(reachable)
    if !summary.isHittable {
      let geometry = XCTAttachment(
        string: """
          Transfer summary hit-test diagnostic (synthetic UI fixture)
          App frame: \(app.frame)
          List exists/hittable/frame: \(list.exists) / \(list.isHittable) / \(list.frame)
          File exists/hittable/frame: \(file.exists) / \(file.isHittable) / \(file.frame)
          Summary exists/hittable/frame: \(summary.exists) / \(summary.isHittable) / \(summary.frame)
          Dock frame: \(NavigationObstructions.bottomFrame(in: app))
          """)
      geometry.name = "storm-transfer-summary-hit-test-geometry-synthetic"
      geometry.lifetime = .keepAlways
      add(geometry)
      capture(app, name: "storm-transfer-summary-unhittable-synthetic")
    }
    assertTransferSummaryIsVisible(summary, in: app)
    XCTAssertTrue(file.isHittable)
    XCTAssertLessThanOrEqual(file.frame.maxY, summary.frame.minY)
  }

  @MainActor
  private func assertTransferSummaryIsVisible(_ summary: XCUIElement, in app: XCUIApplication) {
    XCTAssertTrue(summary.exists)
    let frame = summary.frame
    XCTAssertFalse(frame.isEmpty)
    XCTAssertTrue(app.frame.contains(frame), "Transfer summary must remain on-screen.")
    XCTAssertFalse(
      frame.intersects(NavigationObstructions.bottomFrame(in: app)),
      "Transfer summary must remain above the dock.")
  }

  @MainActor
  private func tapTransferSummary(_ summary: XCUIElement, in app: XCUIApplication) {
    assertTransferSummaryIsVisible(summary, in: app)
    let frame = summary.frame
    let screen = app.frame
    app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
      .withOffset(CGVector(dx: frame.midX - screen.minX, dy: frame.midY - screen.minY))
      .tap()
  }

  @MainActor
  func testStormFileRowDividersCanBeHidden() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--ui-theme", "dark"]
    app.launch()
    defer { app.terminate() }
    let plan = app.buttons["files.item.project-plan"]
    XCTAssertTrue(plan.waitForExistence(timeout: 10))
    let usesCompactDock = FilesBrowserChrome.isCompact(in: app)
    capture(app, name: "storm-dark-files-dividers-on-synthetic")

    let appearanceForm = app.collectionViews["screen.appearance"]
    func openAppearance() throws {
      try NavigationJourney.open("settings", in: app)
      if usesCompactDock || !appearanceForm.exists {
        // Appearance is the first Settings row. Wait on the action itself.
        let appearance = app.buttons["settings.appearance-link"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        appearance.tap()
      }
      XCTAssertTrue(appearanceForm.waitForExistence(timeout: 5))
    }

    try openAppearance()
    changeStormDividerSwitch(in: appearanceForm, app: app, from: "1", to: "0")
    let backToSettings = app.navigationBars["Appearance"].buttons["Settings"]
    backToSettings.tap()
    if usesCompactDock {
      let closeSettings = app.buttons["settings.close"]
      XCTAssertTrue(closeSettings.waitForExistence(timeout: 5))
      closeSettings.tap()
    } else {
      try NavigationJourney.open("personal", in: app)
    }
    XCTAssertTrue(plan.waitForExistence(timeout: 5))
    capture(app, name: "storm-dark-files-dividers-off-synthetic")

    try openAppearance()
    changeStormDividerSwitch(in: appearanceForm, app: app, from: "0", to: "1")
  }

  @MainActor
  private func changeStormDividerSwitch(
    in appearance: XCUIElement, app: XCUIApplication, from initial: String, to expected: String
  ) {
    // The divider switch is the final row. Scroll before resolving the virtualized control.
    appearance.swipeUp()
    let control = appearance.switches["settings.file-row-dividers"]
    var hittable = control.isHittable
    for _ in 0..<5 {
      if hittable { break }
      appearance.swipeUp()
      hittable = control.isHittable
    }
    guard hittable else {
      captureSyntheticState(app, name: "storm-divider-switch-unavailable")
      return XCTFail("The file row divider switch must be hittable.")
    }
    XCTAssertEqual(control.value as? String, initial)
    // SwiftUI can report the whole row as the switch element. Tap the trailing switch itself.
    control.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", expected), object: control)
    let outcome = XCTWaiter.wait(for: [changed], timeout: 5)
    if outcome != .completed {
      captureSyntheticState(app, name: "storm-divider-switch-state-unverified")
    }
    XCTAssertEqual(outcome, .completed)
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
