import XCTest

@testable import Raiun

final class DocumentSourceIndexTests: XCTestCase {
  func testPreviewReturnsToTheSameSelectionUnlessTheReaderScrolls() {
    let source = "# Title\r\n\r\n猫🐾\n\nNext"
    let lines: [Int?] = [1, 3, nil, 5]
    var anchor = MarkdownReadingPosition(source: source, selection: 9..<11, lines: lines)
    XCTAssertEqual(anchor.block, 1)
    anchor.block = 3
    XCTAssertEqual(anchor.selection(in: source, lines: lines), 9..<11)
    anchor.userScrolled = true
    XCTAssertEqual(anchor.selection(in: source, lines: lines), 13..<13)
    anchor.block = 2
    XCTAssertEqual(anchor.selection(in: source, lines: lines), 9..<11)
    anchor.block = 9
    XCTAssertEqual(anchor.selection(in: source, lines: lines), 9..<11)
  }

  func testReaderFirstCanRevealSourceWithoutInventingASelection() {
    var anchor = MarkdownReadingPosition()
    XCTAssertNil(anchor.selection(in: "A\nB", lines: [1, 2]))
    anchor.block = 1
    anchor.userScrolled = true
    XCTAssertEqual(anchor.selection(in: "A\nB", lines: [1, 2]), 2..<2)
    XCTAssertNil(anchor.selection(in: "A", lines: [1, 2]))
  }

  func testOffsetsRespectGraphemesAndMixedEndings() {
    let index = DocumentSourceIndex("🐈 A\r\na\ré\n")
    XCTAssertEqual(index.matches("a"), [2..<3, 4..<5])
    XCTAssertEqual(index.lines.map(String.init), ["🐈 A", "a", "é", ""])
    XCTAssertEqual(index.offsets, [0, 4, 6, 8])
    XCTAssertEqual(index.words, 4)
    XCTAssertEqual(index.characters, 8)
    XCTAssertEqual(index.matches(""), [])
    XCTAssertEqual(index.matches("👩"), [])
  }

  func testNeverSplitsEmojiAndReplaceChangesOnlyReviewedMatch() throws {
    let index = DocumentSourceIndex("👩🏽‍💻 東京 東京\r\ne\u{301}")
    XCTAssertTrue(index.matches("👩").isEmpty)
    let match = try XCTUnwrap(index.matches("東京").last)
    let result = try XCTUnwrap(index.replacing(match, with: "京都"))
    XCTAssertEqual(Array(result.text.utf8), Array("👩🏽‍💻 東京 京都\r\ne\u{301}".utf8))
    XCTAssertEqual(result.selection, 5..<7)
    XCTAssertNil(index.replacing(12..<222, with: "x"))
  }

  func testHeadingNavigationSkipsFencesAndIndentedCode() {
    let source = "# First\n~~~swift\n# code\n~~~\n    # code\n## Next\n#tag"
    XCTAssertEqual(DocumentSourceIndex(source).headingIndices(), [0, 5])
  }

  func testCommandsPreserveNewlinesAndExcludeAnUnselectedFinalLine() {
    let text = "one\r\ntwo\r\nthree"
    let range = 0..<8
    XCTAssertEqual(
      DocumentSourceEdit.tasks.apply(to: text, selection: range)?.text,
      "- [ ] one\r\n- [ ] two\r\nthree")
    XCTAssertEqual(
      DocumentSourceEdit.numbered.apply(to: text, selection: range)?.text,
      "1. one\r\n2. two\r\nthree")
    XCTAssertEqual(
      DocumentSourceEdit.quote.apply(to: text, selection: range)?.text,
      "> one\r\n> two\r\nthree")
  }
}
