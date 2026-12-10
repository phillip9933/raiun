import Foundation
import XCTest

@testable import Raiun

final class ShareNameSearchRequestTests: XCTestCase {
  func testSeedsOnlyTheLiteralBasenameWithoutDecodingPathsOrURLs() {
    XCTAssertEqual(ShareNameSearchRequest.pattern(from: "/Private/Projects/Plan.txt"), "Plan.txt")
    XCTAssertEqual(ShareNameSearchRequest.pattern(from: "/Projects/Specs/"), "Specs")
    XCTAssertEqual(ShareNameSearchRequest.pattern(from: "/literal%2Fname.md"), "literal%2Fname.md")
    XCTAssertEqual(ShareNameSearchRequest.pattern(from: "/ leading name.txt "), "leading name.txt")
    let decomposed = "e\u{0301}.txt"
    XCTAssertEqual(
      ShareNameSearchRequest.pattern(from: "/" + decomposed).map { Data($0.utf8) },
      Data(decomposed.utf8))
  }

  func testAbsentRootUnsafeAndOversizedMetadataHaveNoSearchAction() {
    for path in [
      nil, "", "/", "///", "/ ", "/.", "/..", "/line\nbreak", "/control\u{0000}name",
      "/bad\u{FFFE}name", "https://cloud.example.invalid/s/private-token", "/folder\\name",
      "/" + String(repeating: "a", count: 4_096),
    ] as [String?] {
      XCTAssertNil(ShareNameSearchRequest.pattern(from: path))
    }
    XCTAssertNotNil(
      ShareNameSearchRequest.pattern(from: "/" + String(repeating: "a", count: 4_095)))
  }

  func testAnOldRowOrRefreshedInventoryCannotReuseTheSearchRequest() throws {
    let row = UUID()
    let attempt = UUID()
    let request = try XCTUnwrap(
      ShareNameSearchRequest(rowID: row, inventoryAttempt: attempt, path: "/Folder/Plan.txt"))
    XCTAssertTrue(request.matches(rowID: row, inventoryAttempt: attempt, path: "/Folder/Plan.txt"))
    XCTAssertFalse(
      request.matches(rowID: UUID(), inventoryAttempt: attempt, path: "/Folder/Plan.txt"))
    XCTAssertFalse(request.matches(rowID: row, inventoryAttempt: UUID(), path: "/Folder/Plan.txt"))
    XCTAssertFalse(
      request.matches(rowID: row, inventoryAttempt: attempt, path: "/Folder/Other.txt"))
    XCTAssertFalse(request.matches(rowID: row, inventoryAttempt: attempt, path: nil))
    XCTAssertFalse(String(reflecting: request).contains("/Folder/"))
  }

  func testUnicodeEquivalentAndCaseChangedNamesDoNotReuseTheSnapshotSeed() throws {
    let row = UUID()
    let attempt = UUID()
    let request = try XCTUnwrap(
      ShareNameSearchRequest(rowID: row, inventoryAttempt: attempt, path: "/é.txt"))
    XCTAssertFalse(request.matches(rowID: row, inventoryAttempt: attempt, path: "/e\u{0301}.txt"))
    XCTAssertFalse(request.matches(rowID: row, inventoryAttempt: attempt, path: "/É.txt"))
  }
}
