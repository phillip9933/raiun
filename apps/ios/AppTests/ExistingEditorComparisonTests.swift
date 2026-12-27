import XCTest

@testable import Raiun

final class ExistingEditorComparisonTests: XCTestCase {
  func testReportsOnlyChangedLinesWithSeparateNumbersForEachVersion() {
    let result = ExistingEditorComparison.compare(
      cloud: "Common\r\nPrevious\r\nShared\r\nEnd",
      draft: "Common\r\nReplacement\r\nShared\r\nExtra\r\nEnd")
    XCTAssertFalse(result.limited)
    XCTAssertEqual(
      result.lines,
      [
        .init(change: .removed, number: 2, text: "Previous\r\n"),
        .init(change: .inserted, number: 2, text: "Replacement\r\n"),
        .init(change: .inserted, number: 4, text: "Extra\r\n"),
      ])
  }

  func testExactLineEndingsAndUnicodeSurviveComparison() {
    let result = ExistingEditorComparison.compare(cloud: "café\r\nline", draft: "cafe\u{301}\nline")
    XCTAssertFalse(result.limited)
    XCTAssertEqual(
      result.lines.map { Array($0.text.utf8) },
      [
        Array("café\r\n".utf8), Array("cafe\u{301}\n".utf8),
      ])
  }

  func testBoundsWorkAfterRemovingSharedEdges() {
    let prefix = String(repeating: "shared line\n", count: 600)
    XCTAssertEqual(
      ExistingEditorComparison.compare(cloud: prefix + "previous", draft: prefix + "current")
        .lines.map(\.number), [601, 601])
    let different = String(repeating: "different\n", count: 301)
    XCTAssertTrue(ExistingEditorComparison.compare(cloud: prefix, draft: different).limited)
  }
}
