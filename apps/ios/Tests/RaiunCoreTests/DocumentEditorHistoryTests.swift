import Foundation
import XCTest

@testable import RaiunCore

final class DocumentEditorHistoryTests: XCTestCase {
  func testUndoAndRedoRestoreTextAndSelection() {
    var history = DocumentEditorHistory(text: "a😀b", selection: 1..<2)
    history.edit(
      currentText: "a😀b", currentSelection: 1..<2, nextText: "a😀bc", nextSelection: 4..<4)

    XCTAssertEqual(
      history.undo(currentText: "a😀bc", currentSelection: 4..<4),
      DocumentEditorHistory.Field(text: "a😀b", selection: 1..<2))
    XCTAssertEqual(
      history.redo(currentText: "a😀b", currentSelection: 1..<2),
      DocumentEditorHistory.Field(text: "a😀bc", selection: 4..<4))
  }

  func testFormattingEditCanUndoRedoAndNewTypingStartsABranch() {
    var history = DocumentEditorHistory(text: "abc", selection: 1..<2)
    history.edit(
      currentText: "abc", currentSelection: 1..<2,
      nextText: "a**b**c", nextSelection: 3..<4)

    XCTAssertEqual(history.undo(currentText: "a**b**c", currentSelection: 3..<4).text, "abc")
    XCTAssertEqual(history.redo(currentText: "abc", currentSelection: 1..<2).text, "a**b**c")
    _ = history.undo(currentText: "a**b**c", currentSelection: 3..<4)
    history.edit(currentText: "abc", currentSelection: 1..<2, nextText: "aBc", nextSelection: 2..<2)

    XCTAssertFalse(history.canRedo)
    XCTAssertEqual(history.undo(currentText: "aBc", currentSelection: 2..<2).text, "abc")
  }

  func testUnicodeEquivalentEditsRetainTheExactUTF8Bytes() {
    let composed = "\u{00e9}"
    let decomposed = "e\u{0301}"
    var history = DocumentEditorHistory(text: composed)
    history.edit(
      currentText: composed, currentSelection: 1..<1,
      nextText: decomposed, nextSelection: 1..<1)

    XCTAssertTrue(history.canUndo)
    let undone = history.undo(currentText: decomposed, currentSelection: 1..<1)
    XCTAssertEqual(Array(undone.text.utf8), Array(composed.utf8))
    let redone = history.redo(currentText: composed, currentSelection: 1..<1)
    XCTAssertEqual(Array(redone.text.utf8), Array(decomposed.utf8))
  }

  func testHistoryRetainsOnlyTheNewestTwentyUndoSteps() {
    var history = DocumentEditorHistory()
    var text = ""
    for _ in 0..<25 {
      let previous = text
      text.append("x")
      history.edit(
        currentText: previous, currentSelection: previous.count..<previous.count,
        nextText: text, nextSelection: text.count..<text.count)
    }

    XCTAssertEqual(history.retainedEntryCount, 20)
    for _ in 0..<20 {
      history.undo(currentText: history.field.text, currentSelection: history.field.selection)
    }
    XCTAssertEqual(history.field.text, "xxxxx")
    XCTAssertFalse(history.canUndo)
  }

  func testHistoryMemoryBudgetEvictsOldSnapshotsByUTF8Size() {
    var history = DocumentEditorHistory()
    var text = String(repeating: "a", count: TextEditorDocument.maximumBytes)
    for index in 0..<25 {
      let previous = text
      text.replaceSubrange(
        text.startIndex..<text.index(after: text.startIndex),
        with: index.isMultiple(of: 2) ? "b" : "c")
      history.edit(
        currentText: previous, currentSelection: 0..<0,
        nextText: text, nextSelection: 1..<1)
    }

    XCTAssertLessThanOrEqual(history.retainedUTF8Bytes, DocumentEditorHistory.historyByteLimit)
    XCTAssertLessThanOrEqual(history.retainedEntryCount, DocumentEditorHistory.historyEntryLimit)
    XCTAssertGreaterThan(history.retainedEntryCount, 0)
  }

  func testExternalReplacementClearsHistoryAndSelectionsAreClamped() {
    var history = DocumentEditorHistory(text: "abc", selection: -4..<12)
    XCTAssertEqual(history.field.selection, 0..<3)
    history.edit(
      currentText: "abc", currentSelection: 0..<3, nextText: "abcd", nextSelection: 4..<4)
    history.synchronize(text: "server replacement", selection: 99..<120)

    XCTAssertFalse(history.canUndo)
    XCTAssertFalse(history.canRedo)
    XCTAssertEqual(history.field.text, "server replacement")
    XCTAssertEqual(history.field.selection, "server replacement".count..<"server replacement".count)
  }
}
