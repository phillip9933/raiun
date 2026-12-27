import XCTest

@testable import Raiun

final class OCNoteFormattingStateTests: XCTestCase {
  func testRejectsUnknownDuplicateAndHistoryMarks() throws {
    for ids in [["editor"], ["tasks", "tasks"], ["undo"], ["redo"]] {
      XCTAssertNil(OCNoteFormattingState(["active": ids, "canUndo": true, "canRedo": false]))
    }
    let state = try XCTUnwrap(
      OCNoteFormattingState(["active": ["bold", "heading1"], "canUndo": true, "canRedo": false]))
    XCTAssertTrue(state.active.contains(.heading1))
    XCTAssertTrue(state.available(.undo))
    XCTAssertFalse(state.available(.redo))
    XCTAssertTrue(state.available(.tasks))
  }
}
