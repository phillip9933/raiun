import XCTest

/// Native interaction with the exact shared controls and a memory-only text binding.
final class DocumentEditorUndoUITests: XCTestCase {
  @MainActor
  func testMarkdownToolbarUndoRedoRestoresTextAndSelection() {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }

    let content = app.staticTexts["undo-fixture.content"]
    let selection = app.staticTexts["undo-fixture.selection"]
    let bold = app.buttons["undo-fixture.bold"]
    expect(content, label: "Storm")
    expect(selection, label: "0:5")
    openMore(in: app)
    let undo = app.buttons["undo-fixture.undo"]
    let redo = app.buttons["undo-fixture.redo"]
    XCTAssertTrue(undo.waitForExistence(timeout: 2))
    XCTAssertTrue(redo.waitForExistence(timeout: 2))
    XCTAssertFalse(undo.isEnabled)
    XCTAssertFalse(redo.isEnabled)
    content.tap()
    XCTAssertTrue(bold.isHittable)
    bold.tap()
    expect(content, label: "**Storm**")
    expect(selection, label: "2:7")
    openMore(in: app)
    XCTAssertTrue(undo.waitForExistence(timeout: 2))
    XCTAssertTrue(undo.isHittable && undo.isEnabled, "Undo remains named and reachable in More.")
    undo.tap()
    expect(content, label: "Storm")
    expect(selection, label: "0:5")
    openMore(in: app)
    XCTAssertTrue(redo.waitForExistence(timeout: 2))
    XCTAssertTrue(redo.isHittable && redo.isEnabled, "Redo remains named and reachable in More.")
    redo.tap()
    expect(content, label: "**Storm**")
    expect(selection, label: "2:7")
  }

  @MainActor
  func testToolbarOrderSavesAndCancelKeepsTheSavedOrder() {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    let bold = app.buttons["undo-fixture.bold"]
    let italic = app.buttons["undo-fixture.italic"]
    XCTAssertTrue(bold.waitForExistence(timeout: 5))
    XCTAssertTrue(bold.isHittable && italic.isHittable)
    XCTAssertLessThanOrEqual(bold.frame.maxX, italic.frame.minX)
    openOrder(in: app)
    app.buttons["undo-fixture.move-down.bold"].tap()
    app.buttons["undo-fixture.order-save"].tap()
    XCTAssertTrue(italic.waitForExistence(timeout: 5))
    XCTAssertLessThan(italic.frame.minX, bold.frame.minX)

    openOrder(in: app)
    app.buttons["undo-fixture.move-up.bold"].tap()
    app.buttons["undo-fixture.order-cancel"].tap()
    XCTAssertTrue(italic.waitForExistence(timeout: 5))
    XCTAssertLessThan(italic.frame.minX, bold.frame.minX)
    expect(app.staticTexts["undo-fixture.selection"], label: "0:5")

    app.terminate()
    app.launch()
    XCTAssertTrue(italic.waitForExistence(timeout: 5))
    XCTAssertLessThan(italic.frame.minX, bold.frame.minX)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "synthetic-editor-toolbar-saved-order"
    screenshot.lifetime = .keepAlways
    add(screenshot)
  }

  @MainActor
  func testToolbarOrderResetRestoresAndroidDefault() {
    continueAfterFailure = false
    let app = launch()
    defer { app.terminate() }
    openOrder(in: app)
    let moveBoldUp = app.buttons["undo-fixture.move-up.bold"]
    let reset = app.buttons["undo-fixture.order-reset"]
    XCTAssertTrue(moveBoldUp.waitForExistence(timeout: 5))
    XCTAssertFalse(moveBoldUp.isEnabled)
    XCTAssertFalse(reset.isEnabled)
    app.buttons["undo-fixture.move-down.bold"].tap()
    XCTAssertTrue(moveBoldUp.isEnabled)
    XCTAssertTrue(reset.isEnabled)
    reset.tap()
    XCTAssertFalse(moveBoldUp.isEnabled)
    XCTAssertFalse(reset.isEnabled)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "synthetic-editor-toolbar-order"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    app.buttons["undo-fixture.order-save"].tap()
    let bold = app.buttons["undo-fixture.bold"]
    let italic = app.buttons["undo-fixture.italic"]
    XCTAssertTrue(bold.waitForExistence(timeout: 5))
    XCTAssertLessThan(bold.frame.minX, italic.frame.minX)
  }

  @MainActor
  func testNoteOrderAtAccessibilitySizeKeepsArrowsIndependentAndResetPending() {
    continueAfterFailure = false
    let app = launch(noteFormatting: true)
    defer { app.terminate() }
    let up = app.buttons["ocnote.formatting.move-up.bold"]
    let down = app.buttons["ocnote.formatting.move-down.bold"]
    let reset = app.buttons["ocnote.formatting.order-reset"]
    let save = app.buttons["ocnote.formatting.order-save"]
    let cancel = app.buttons["ocnote.formatting.order-cancel"]
    func reviewOrder() {
      let menu = app.buttons["ocnote.formatting.overflow"]
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      menu.tap()
      let edit = app.buttons["ocnote.formatting.rearrange"]
      XCTAssertTrue(edit.waitForExistence(timeout: 5))
      edit.tap()
      XCTAssertTrue(up.waitForExistence(timeout: 5))
    }

    reviewOrder()
    XCTAssertFalse(up.isEnabled)
    XCTAssertFalse(reset.isEnabled)
    XCTAssertTrue(down.isHittable)
    XCTAssertFalse(up.frame.intersects(down.frame))
    down.tap()
    XCTAssertTrue(up.isEnabled)
    XCTAssertTrue(reset.isEnabled)
    save.tap()
    XCTAssertTrue(save.waitForNonExistence(timeout: 5))

    reviewOrder()
    XCTAssertTrue(up.isEnabled)
    reset.tap()
    XCTAssertFalse(up.isEnabled)
    cancel.tap()
    XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))

    reviewOrder()
    XCTAssertTrue(up.isEnabled)
    up.tap()
    XCTAssertFalse(up.isEnabled)
    XCTAssertFalse(reset.isEnabled)
    save.tap()
  }

  @MainActor
  private func launch(noteFormatting: Bool = false) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-document-editor-history-test", "--ui-theme", "light",
    ]
    if noteFormatting { app.launchArguments.append("--ui-note-formatting-test") }
    app.launchEnvironment["RAIUN_UI_EDITOR_TOOLBAR_FIXTURE"] = UUID().uuidString
    app.launch()
    return app
  }

  @MainActor
  private func openOrder(in app: XCUIApplication) {
    openMore(in: app)
    let rearrange = app.buttons["undo-fixture.rearrange"]
    XCTAssertTrue(rearrange.waitForExistence(timeout: 5))
    rearrange.tap()
    XCTAssertTrue(app.navigationBars["Rearrange actions"].waitForExistence(timeout: 5))
  }

  @MainActor
  private func openMore(in app: XCUIApplication) {
    let more = app.buttons["undo-fixture.more"]
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND hittable == true AND enabled == true"),
      object: more)
    let result = XCTWaiter.wait(for: [ready], timeout: 5)
    guard result == .completed else {
      let screenshot = XCTAttachment(screenshot: app.screenshot())
      screenshot.name = "synthetic-editor-toolbar-more-unavailable"
      screenshot.lifetime = .keepAlways
      add(screenshot)
      let hierarchy = XCTAttachment(string: app.debugDescription)
      hierarchy.name = "synthetic-editor-toolbar-more-hierarchy"
      hierarchy.lifetime = .keepAlways
      add(hierarchy)
      return XCTFail("More editor actions must be visible and respond to touch.")
    }
    more.tap()
  }

  @MainActor
  private func expect(_ element: XCUIElement, label: String) {
    let observation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND label == %@", label), object: element)
    XCTAssertEqual(XCTWaiter.wait(for: [observation], timeout: 5), .completed)
  }
}
