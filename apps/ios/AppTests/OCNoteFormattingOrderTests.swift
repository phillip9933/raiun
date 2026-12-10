import XCTest

@testable import Raiun

final class OCNoteFormattingOrderTests: XCTestCase {
  func testSavedOrderKeepsKnownActionsOnceAndAppendsNewDefaults() {
    let result = OCNoteFormattingOrder.ordered(
      defaults: ["bold", "italic", "undo"], saved: ["undo", "removed", "undo", "bold"])
    XCTAssertEqual(result, ["undo", "bold", "italic"])
  }
}
