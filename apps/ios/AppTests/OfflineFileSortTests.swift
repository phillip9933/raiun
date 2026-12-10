import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class OfflineFileSortTests: XCTestCase {
  func testCreatedSortUsesSavedListingMetadataWithoutInventingDates() {
    let newer = record("new", name: "A.txt", created: 200)
    let older = record("old", name: "Z.txt", created: 100)
    let unknown = record("unknown", name: "Unknown.txt", created: nil)
    let records = [newer, unknown, older]

    XCTAssertEqual(
      OfflineFileSort.created.ordered(records, ascending: true).map(\.id),
      [unknown.id, older.id, newer.id])
    XCTAssertEqual(
      OfflineFileSort.created.ordered(records, ascending: false).map(\.id),
      [newer.id, older.id, unknown.id])
    XCTAssertNil(unknown.item.listedCreationDate)
  }

  func testCreatedSortRetainsNameThenStableRecordIDTies() {
    let first = record("a", name: "Same.txt", created: 100)
    let second = record("b", name: "Same.txt", created: 100)
    let last = record("c", name: "Z.txt", created: 100)
    let records = [second, last, first]

    XCTAssertEqual(
      OfflineFileSort.created.ordered(records, ascending: true).map(\.id), ["a", "b", "c"])
    XCTAssertEqual(
      OfflineFileSort.created.ordered(records, ascending: false).map(\.id), ["c", "a", "b"])
  }

  private func record(_ id: String, name: String, created: TimeInterval?) -> OfflineRecord {
    OfflineRecord(
      id: id, accountID: "synthetic-account",
      item: CloudItem(
        id: id, name: name, url: URL(string: "https://example.invalid/\(id)")!,
        isFolder: false, size: 42, modifiedAt: nil, etag: nil,
        listedCreationDate: created.map { Date(timeIntervalSince1970: $0) }),
      spaceID: "synthetic-space", savedAt: Date(timeIntervalSince1970: 300))
  }
}
