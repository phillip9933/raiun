import Foundation
import XCTest

@testable import Raiun

final class SearchResultPathsTests: XCTestCase {
  func testShortestParentSuffixUsesOnlyDisplayedConflicts() {
    let paths: [SearchResultPaths.Location] = [
      .init(name: "Invoice.pdf", space: "Personal", parent: ["2025", "Orders"]),
      .init(name: "invoice.pdf", space: "Personal", parent: ["2026", "Orders"]),
      .init(name: "Invoice.pdf", space: "Personal", parent: ["Work", "Payments"]),
      .init(name: "Invoice.pdf", space: "Team", parent: ["Shared", "Orders"]),
      .init(name: "Readme.md", space: "Personal", parent: ["2025", "Orders"]),
    ]
    XCTAssertEqual(
      SearchResultPaths.distinguishingParents(paths),
      ["2025 / Orders", "2026 / Orders", "Payments", nil, nil])
  }

  func testRelativePathDoesNotExposeAnUnrelatedParent() {
    let space = URL(string: "https://example.test/dav/spaces/personal")!
    XCTAssertEqual(
      SearchResultPaths.relativeParent(
        of: space.appendingPathComponent("A%/report.pdf"), root: space),
      ["A%"])
    XCTAssertNil(
      SearchResultPaths.relativeParent(
        of: URL(string: "https://example.test/dav/spaces/personal-other/report.pdf")!, root: space))
  }
}
