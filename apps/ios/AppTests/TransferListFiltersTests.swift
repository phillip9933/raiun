import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class TransferListFiltersTests: XCTestCase {
  func testCombinedFiltersUseTransferStartAndDirection() {
    var filters = TransferListFilters()
    filters.direction = .uploads
    filters.fileType = .documents
    filters.status = .attention
    XCTAssertTrue(filters.matches(entry(name: "report.PDF", status: .failed, direction: .upload)))
    XCTAssertFalse(
      filters.matches(entry(name: "report.PDF", status: .failed, direction: .download)))
    XCTAssertFalse(
      filters.matches(entry(name: "report.PDF", status: .completed, direction: .upload)))
    XCTAssertFalse(filters.matches(entry(name: "photo.JPG", status: .failed, direction: .upload)))
  }

  func testSucceededIncludesAlreadyPresentAndAttentionIncludesInterrupted() {
    var filters = TransferListFilters()
    filters.status = .succeeded
    XCTAssertTrue(filters.matches(entry(status: .alreadyPresent)))
    XCTAssertFalse(filters.matches(entry(status: .interrupted)))
    filters.status = .attention
    XCTAssertTrue(filters.matches(entry(status: .interrupted)))
    XCTAssertFalse(filters.matches(entry(status: .cancelled)))
    filters.status = .active
    for status in [TransferEntry.Status.preparing, .uploading, .downloading] {
      XCTAssertTrue(filters.matches(entry(status: status)))
    }
  }

  func testDateRangeIncludesLocalDaysAcrossDaylightSavingBoundary() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
    let now = try XCTUnwrap(
      calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12)))
    let today = calendar.startOfDay(for: now)
    let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: today))
    let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
    var filters = TransferListFilters()
    filters.date = .week
    XCTAssertTrue(filters.matches(entry(startedAt: start), now: now, calendar: calendar))
    XCTAssertFalse(
      filters.matches(entry(startedAt: start.addingTimeInterval(-1)), now: now, calendar: calendar))
    XCTAssertFalse(filters.matches(entry(startedAt: tomorrow), now: now, calendar: calendar))
    filters.date = .all
    XCTAssertTrue(
      filters.matches(entry(startedAt: start.addingTimeInterval(-1)), now: now, calendar: calendar))
  }

  func testCustomDatesIncludeWholeLocalEndDayAndRejectReversedDraftWithoutChangingFilter() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
    let start = try XCTUnwrap(
      calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 14)))
    let end = try XCTUnwrap(
      calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 8)))
    let first = calendar.startOfDay(for: start)
    let nextDay = try XCTUnwrap(
      calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)))
    var filters = TransferListFilters()
    XCTAssertTrue(filters.setCustomDates(start: start, end: end, calendar: calendar))
    XCTAssertEqual(filters.date, .custom)
    XCTAssertTrue(filters.matches(entry(startedAt: first), calendar: calendar))
    XCTAssertTrue(
      filters.matches(entry(startedAt: nextDay.addingTimeInterval(-1)), calendar: calendar))
    XCTAssertFalse(
      filters.matches(entry(startedAt: first.addingTimeInterval(-1)), calendar: calendar))
    XCTAssertFalse(filters.matches(entry(startedAt: nextDay), calendar: calendar))
    XCTAssertFalse(filters.setCustomDates(start: nextDay, end: start, calendar: calendar))
    XCTAssertEqual(filters.customStart, first)
    XCTAssertEqual(filters.customEnd, calendar.startOfDay(for: end))
    XCTAssertEqual(filters.date, .custom)
    filters.date = .all
    XCTAssertTrue(filters.matches(entry(startedAt: nextDay), calendar: calendar))
  }

  private func entry(
    name: String = "notes.txt", status: TransferEntry.Status = .completed,
    direction: TransferEntry.Direction = .download, startedAt: Date = Date()
  ) -> TransferEntry {
    let url = URL(string: "https://cloud.example.invalid/dav/")!
    return TransferEntry(
      id: "transfer", accountID: "account",
      item: CloudItem(
        id: "item", name: name, url: url, isFolder: false, size: 10, modifiedAt: nil, etag: nil),
      space: CloudSpace(id: "space", name: "Personal", davRoot: url, rootItemID: "root"),
      startedAt: startedAt, status: status, received: 0, direction: direction)
  }
}
