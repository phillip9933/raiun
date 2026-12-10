import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class OfflineDownloadReviewTests: XCTestCase {
  private let account = "11111111-1111-4111-8111-111111111111"

  func testEmptySummaryHasNoUnknownSizes() {
    let summary = OfflineDownloadSummary([])
    XCTAssertEqual(summary.count, 0)
    XCTAssertEqual(summary.knownBytes, 0)
    XCTAssertEqual(summary.unknownSizeCount, 0)
  }

  func testSummaryCountsOnlyKnownNonnegativeBytes() {
    let summary = OfflineDownloadSummary([record(size: 4), record(size: nil), record(size: -1)])
    XCTAssertEqual(summary.count, 3)
    XCTAssertEqual(summary.knownBytes, 4)
    XCTAssertEqual(summary.unknownSizeCount, 2)
  }

  func testOverflowNeverDisplaysAFalseSmallStorageTotal() {
    let summary = OfflineDownloadSummary([record(size: .max), record(size: 1)])
    XCTAssertEqual(summary.count, 2)
    XCTAssertNil(summary.knownBytes)
  }

  func testSelectionTogglesExactRecordsAndRefusesAnotherAccount() {
    let own = record(size: 4)
    let foreign = OfflineRecord(accountID: UUID().uuidString, item: own.item, spaceID: "personal")
    var selection = OfflineDownloadSelection()
    selection.toggle(own, accountID: account)
    selection.toggle(foreign, accountID: account)
    XCTAssertEqual(selection.records, [own])
    selection.toggle(own, accountID: account)
    XCTAssertTrue(selection.records.isEmpty)
  }

  func testReplacementAndRemovedRecordsLeaveSelectionWithoutSelectingTheirSuccessors() {
    let old = record(size: 4)
    let unchanged = record(size: 8)
    let replacement = OfflineRecord(
      accountID: account, item: old.item, spaceID: old.spaceID,
      savedAt: old.savedAt.addingTimeInterval(1))
    var selection = OfflineDownloadSelection()
    selection.toggle(old, accountID: account)
    selection.toggle(unchanged, accountID: account)
    selection.retainExisting([replacement, unchanged])
    XCTAssertEqual(selection.records, [unchanged])
    selection.retainExisting([])
    XCTAssertTrue(selection.records.isEmpty)
  }

  private func record(size: Int64?) -> OfflineRecord {
    OfflineRecord(
      accountID: account,
      item: CloudItem(
        id: UUID().uuidString, name: "synthetic.txt",
        url: URL(string: "https://cloud.example.invalid/synthetic.txt")!, isFolder: false,
        size: size, modifiedAt: nil, etag: "\"v1\""), spaceID: "personal")
  }
}
