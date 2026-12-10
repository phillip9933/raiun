import XCTest

/// Native interaction with the exact shared controls and a memory-only text binding.
final class DocumentEditorUndoUITests: XCTestCase {
  @MainActor
  func testMarkdownToolbarUndoRedoRestoresTextAndSelection() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "--ui-document-editor-history-test", "--ui-theme", "light",
    ]
    app.launch()
    defer { app.terminate() }

    let content = app.staticTexts["undo-fixture.content"]
    let selection = app.staticTexts["undo-fixture.selection"]
    let bold = app.buttons["undo-fixture.bold"]
    let undo = app.buttons["undo-fixture.undo"]
    let redo = app.buttons["undo-fixture.redo"]
    expect(content, label: "Storm")
    expect(selection, label: "0:5")
    XCTAssertFalse(undo.isEnabled)
    XCTAssertFalse(redo.isEnabled)
    XCTAssertTrue(bold.isHittable)
    bold.tap()
    expect(content, label: "**Storm**")
    expect(selection, label: "2:7")
    XCTAssertTrue(undo.isHittable && undo.isEnabled)
    undo.tap()
    expect(content, label: "Storm")
    expect(selection, label: "0:5")
    XCTAssertTrue(redo.isHittable && redo.isEnabled)
    redo.tap()
    expect(content, label: "**Storm**")
    expect(selection, label: "2:7")

    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "synthetic-editor-undo-redo"
    screenshot.lifetime = .keepAlways
    add(screenshot)
  }

  @MainActor
  private func expect(_ element: XCUIElement, label: String) {
    let observation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND label == %@", label), object: element)
    XCTAssertEqual(XCTWaiter.wait(for: [observation], timeout: 5), .completed)
  }
}
