import XCTest

@testable import Raiun

final class QuickNoteNameTests: XCTestCase {
  func testNoteTitleUsesOnlyFirstVisibleLine() {
    let note =
      #"{"type":"doc","content":[{"type":"heading","attrs":{"id":"secret"},"content":[{"type":"text","text":"Trip "},{"type":"text","text":"list"},{"type":"hardBreak"},{"type":"text","text":"hidden"}]}]}"#
    XCTAssertEqual(QuickNoteName.fromNote(Data(note.utf8)), "Trip list")
    XCTAssertNil(QuickNoteName.fromNote(Data("invalid".utf8)))
  }

  func testFirstSafeTitleIsOnlyASuggestion() {
    XCTAssertNil(QuickNoteName.suggestion("  \n### \n . "))
    XCTAssertEqual(QuickNoteName.suggestion("\r\n## Shopping:today\r\nOther"), "Shopping today")
    XCTAssertEqual(QuickNoteName.suggestion("../旅行/大阪"), "旅行 大阪")
    XCTAssertEqual(QuickNoteName.suggestion("**Dinner**"), "Dinner")
    XCTAssertEqual(QuickNoteName.suggestion(String(repeating: "旅", count: 90))?.utf8.count, 120)
  }
}
