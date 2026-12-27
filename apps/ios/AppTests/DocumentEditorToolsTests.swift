import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class DocumentEditorToolsTests: XCTestCase {
  func testToolbarDefaultsMatchAndroidEditorActions() {
    XCTAssertEqual(
      DocumentEditorToolbarOrder.defaults(markdown: true),
      [
        "bold", "italic", "heading", "bullet", "link", "code", "undo", "redo", "select-all", "find",
        "tasks", "quote", "numbered",
      ])
    XCTAssertEqual(
      DocumentEditorToolbarOrder.defaults(markdown: false), ["undo", "redo", "select-all", "find"])
  }

  func testToolbarOrderDropsUnknownAndDuplicateIDsAndAppendsMissingActions() {
    XCTAssertEqual(
      DocumentEditorToolbarOrder.decode("redo,unknown,redo,bold", markdown: true),
      [
        "redo", "bold", "italic", "heading", "bullet", "link", "code", "undo", "select-all", "find",
        "tasks", "quote", "numbered",
      ])
    XCTAssertEqual(
      DocumentEditorToolbarOrder.decode("bold,code", markdown: false),
      ["undo", "redo", "select-all", "find"])
  }

  func testToolbarOrderEncodingAndMovementStayWithinTheEditorMode() {
    let moved = (0..<6).reduce(DocumentEditorToolbarOrder.defaults(markdown: true)) { order, _ in
      DocumentEditorToolbarOrder.moving("undo", by: -1, in: order, markdown: true)
    }
    XCTAssertEqual(moved.first, "undo")
    XCTAssertEqual(
      DocumentEditorToolbarOrder.encode(moved, markdown: true), moved.joined(separator: ","))
    XCTAssertEqual(
      DocumentEditorToolbarOrder.moving("undo", by: -1, in: moved, markdown: true), moved)
    XCTAssertEqual(
      DocumentEditorToolbarOrder.moving("bold", by: 1, in: moved, markdown: false),
      DocumentEditorToolbarOrder.defaults(markdown: false))
  }

  func testToolbarFitsOnlyWholeButtonsAndAlwaysReservesMore() {
    XCTAssertEqual(DocumentEditorToolbarOrder.inlineCount(availableWidth: 43, actionCount: 9), 0)
    XCTAssertEqual(DocumentEditorToolbarOrder.inlineCount(availableWidth: 44, actionCount: 9), 0)
    XCTAssertEqual(DocumentEditorToolbarOrder.inlineCount(availableWidth: 320, actionCount: 9), 5)
    XCTAssertEqual(DocumentEditorToolbarOrder.inlineCount(availableWidth: 1_024, actionCount: 3), 3)
  }

  func testBoldKeepsWhitespaceAndWholeUnicodeCharacters() throws {
    let edit = try XCTUnwrap(DocumentSourceEdit.bold.apply(to: " 👩🏽‍💻 é ", selection: 0..<5))
    XCTAssertEqual(edit.text, " **👩🏽‍💻 é** ")
    XCTAssertEqual(edit.selection, 3..<6)
  }

  func testItalicAtInsertionPointKeepsTheCursorInsideMarkers() throws {
    let edit = try XCTUnwrap(DocumentSourceEdit.italic.apply(to: "ab", selection: 1..<1))
    XCTAssertEqual(edit.text, "a**b")
    XCTAssertEqual(edit.selection, 2..<2)
  }

  func testLinePrefixesExcludeTheLineAtTheSelectionEnd() throws {
    let heading = try XCTUnwrap(
      DocumentSourceEdit.heading.apply(to: "one\ntwo\nthree", selection: 2..<8))
    XCTAssertEqual(heading.text, "# one\n# two\nthree")
    XCTAssertEqual(heading.selection, 4..<12)
    let bullet = try XCTUnwrap(DocumentSourceEdit.bullet.apply(to: "one\ntwo", selection: 4..<7))
    XCTAssertEqual(bullet.text, "one\n- two")
  }

  func testLinksEscapeLabelsAndSelectTheDestination() throws {
    let edit = try XCTUnwrap(DocumentSourceEdit.link.apply(to: "[a]\\\nb", selection: 0..<6))
    XCTAssertEqual(edit.text, "[\\[a\\]\\\\ b](https://)")
    let start = edit.text.index(edit.text.startIndex, offsetBy: edit.selection.lowerBound)
    let end = edit.text.index(edit.text.startIndex, offsetBy: edit.selection.upperBound)
    XCTAssertEqual(String(edit.text[start..<end]), "https://")
  }

  func testCodeFencesGrowPastBacktickRunsAndSeparateMultilineSource() throws {
    let inline = try XCTUnwrap(DocumentSourceEdit.code.apply(to: "a``b", selection: 0..<4))
    XCTAssertEqual(inline.text, "```a``b```")
    let block = try XCTUnwrap(DocumentSourceEdit.code.apply(to: "x\na\nbY", selection: 2..<5))
    XCTAssertEqual(block.text, "x\n```\na\nb\n```\nY")
    XCTAssertEqual(block.selection, 6..<9)
  }

  func testOutOfBoundsSelectionsAreRefused() {
    XCTAssertNil(DocumentSourceEdit.bold.apply(to: "abc", selection: 0..<4))
  }

  func testFormattingKeepsAValidSelectionWithCombiningTextAndCRLF() throws {
    let combined = try XCTUnwrap(DocumentSourceEdit.bold.apply(to: "\u{301}", selection: 0..<1))
    XCTAssertEqual(combined.text, "**\u{301}**")
    XCTAssertLessThanOrEqual(combined.selection.upperBound, combined.text.count)

    let source = "one\r\ntwo"
    let fenced = try XCTUnwrap(
      DocumentSourceEdit.code.apply(to: source, selection: 0..<source.count))
    XCTAssertEqual(fenced.text, "```\none\r\ntwo\n```")
  }

  func testMarkdownFormattingSelectionCanBeUndoneAndRedone() throws {
    let source = "Keep **this** line"
    let selection = 5..<13
    let edit = try XCTUnwrap(DocumentSourceEdit.italic.apply(to: source, selection: selection))
    var history = DocumentEditorHistory(text: source, selection: selection)
    history.edit(
      currentText: source, currentSelection: selection,
      nextText: edit.text, nextSelection: edit.selection)

    let undone = history.undo(currentText: edit.text, currentSelection: edit.selection)
    XCTAssertEqual(undone.text, source)
    XCTAssertEqual(undone.selection, selection)
    let redone = history.redo(currentText: undone.text, currentSelection: undone.selection)
    XCTAssertEqual(redone.text, edit.text)
    XCTAssertEqual(redone.selection, edit.selection)
  }
}
