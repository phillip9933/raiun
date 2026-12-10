import Foundation
import XCTest

@testable import Raiun

final class DocumentEditorToolsTests: XCTestCase {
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
}
