import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FavoritesNameSortTests: XCTestCase {
  func testNameSortUsesNaturalNameOrderAndReversesDeterministicTies() {
    let rows = [
      Row(name: "Z.txt", space: "space", resource: "z"),
      Row(name: "File10.txt", space: "space", resource: "10"),
      Row(name: "File2.txt", space: "space", resource: "b"),
      Row(name: "File2.txt", space: "space", resource: "a"),
    ]

    XCTAssertEqual(
      ordered(rows).map(\.resource),
      ["a", "b", "10", "z"])
    XCTAssertEqual(
      ordered(rows, ascending: false).map(\.resource),
      ["z", "10", "b", "a"])
  }

  func testNameSortUsesExactSpaceAndResourceBytesForTies() {
    let rows = [
      Row(name: "Same", space: "a", resource: "b"),
      Row(name: "Same", space: "b", resource: "a"),
      Row(name: "Same", space: "a", resource: "a"),
    ]

    XCTAssertEqual(
      ordered(rows).map { "\($0.space):\($0.resource)" },
      ["a:a", "a:b", "b:a"])
    XCTAssertEqual(
      ordered(rows, ascending: false).map { "\($0.space):\($0.resource)" },
      ["b:a", "a:b", "a:a"])
  }

  func testMetadataOrderUsesTheRequestedFieldAndLeavesUnknownValuesLast() {
    let rows = [
      Row(name: "A", space: "space", resource: "unknown"),
      Row(
        name: "Z.PNG", space: "space", resource: "new",
        modified: Date(timeIntervalSince1970: 20), created: Date(timeIntervalSince1970: 5),
        size: 0, contentType: "image/png"),
      Row(
        name: "B", space: "space", resource: "old",
        modified: Date(timeIntervalSince1970: 10), created: Date(timeIntervalSince1970: 15),
        size: 100, contentType: "application/pdf"),
    ]

    XCTAssertEqual(ordered(rows, by: .dateModified).map(\.resource), ["old", "new", "unknown"])
    XCTAssertEqual(
      ordered(rows, by: .dateModified, ascending: false).map(\.resource),
      ["new", "old", "unknown"])
    XCTAssertEqual(ordered(rows, by: .dateCreated).map(\.resource), ["new", "old", "unknown"])
    XCTAssertEqual(ordered(rows, by: .size).map(\.resource), ["new", "old", "unknown"])
    XCTAssertEqual(ordered(rows, by: .fileType).map(\.resource), ["old", "new", "unknown"])
    XCTAssertEqual(
      ordered(rows, by: .fileType, ascending: false).map(\.resource), ["new", "old", "unknown"])
    XCTAssertEqual(rows[1].sortKey.type, "png")
  }

  #if DEBUG
    func testDisplayRequestFiltersOrdinaryInventoryAndHonorsCancellation() async throws {
      let snapshot = try await FavoritesHostData().snapshot()
      let listing = try FavoritesListing(locators: snapshot.locators, fetchedAt: Date())
      let matching = FavoritesDisplayRequest(
        listingID: listing.id, query: "plan", showHidden: false, sort: BrowserFolderSort())
      let unrelated = FavoritesDisplayRequest(
        listingID: listing.id, query: "other", showHidden: false, sort: BrowserFolderSort())
      let rows = try await matching.displayedRows(listing.rows)
      let unmatched = try await unrelated.displayedRows(listing.rows)
      XCTAssertEqual(rows.map(\.title), ["Plan.txt"])
      XCTAssertTrue(unmatched.isEmpty)

      let cancelled = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
          _ = try await matching.displayedRows(listing.rows)
          return false
        } catch is CancellationError {
          return true
        }
      }.result
      XCTAssertTrue(try cancelled.get())
    }
  #endif

  private func ordered(
    _ rows: [Row], by criterion: BrowserFolderSort.Criterion = .name, ascending: Bool = true
  ) -> [Row] {
    let sort = BrowserFolderSort(criterion: criterion, ascending: ascending)
    return rows.sorted { $0.sortKey.precedes($1.sortKey, sort: sort) }
  }

  private struct Row {
    let name: String
    let space: String
    let resource: String
    var modified: Date? = nil
    var created: Date? = nil
    var size: Int64? = nil
    var contentType: String? = nil

    var sortKey: FavoriteSortKey {
      FavoriteSortKey(
        name: name, spaceID: Data(space.utf8), resourceID: Data(resource.utf8),
        modifiedAt: modified, createdAt: created, size: size, contentType: contentType)
    }
  }
}
