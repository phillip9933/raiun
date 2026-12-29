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

  func testNativeNotesAndLongMarkdownExtensionMatchDocuments() {
    var filters = TransferListFilters()
    filters.fileType = .documents
    for name in ["meeting.OCNOTE", "README.markdown"] {
      XCTAssertTrue(filters.matches(entry(name: name, mime: "application/octet-stream")), name)
      XCTAssertTrue(filters.matches(entry(name: name)), name)
    }
  }

  func testGenericBinaryMimeUsesTheFilenameButSpecificMediaMimeTakesPriority() {
    let media: [(String, TransferListFilters.FileType)] = [
      ("photo.JPG", .images), ("clip.mp4", .videos), ("recording.m4a", .audio),
    ]
    var filters = TransferListFilters()
    for (name, fileType) in media {
      filters.fileType = fileType
      XCTAssertTrue(
        filters.matches(entry(name: name, mime: "Application/Octet-Stream; charset=binary")),
        name)
      XCTAssertFalse(filters.matches(entry(name: "unknown.bin", mime: "application/octet-stream")))
    }
    filters.fileType = .videos
    XCTAssertTrue(filters.matches(entry(name: "clip.jpg", mime: "video/mp4")))
    filters.fileType = .images
    XCTAssertFalse(filters.matches(entry(name: "clip.jpg", mime: "video/mp4")))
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

  func testDiagnosticScopeIsCheckedBeforeTakingTheLatestHundred() {
    let other = entry(accountID: "other")
    let history =
      [other]
      + (0...100).map { index in
        entry(startedAt: Date(timeIntervalSince1970: Double(101 - index)))
      }
    let rows = TransferDiagnostic.recent(history, for: "account")
    XCTAssertEqual(rows.count, 100)
    XCTAssertEqual(rows.first?.startedAt, Date(timeIntervalSince1970: 101))
    XCTAssertEqual(rows.last?.startedAt, Date(timeIntervalSince1970: 2))
    XCTAssertEqual(TransferDiagnostic.recent(history, for: "other").count, 1)
    XCTAssertTrue(TransferDiagnostic.recent(history, for: "").isEmpty)
    XCTAssertTrue(TransferDiagnostic.recent(history, for: "removed").isEmpty)
  }

  func testDiagnosticDoesNotCarryFileOrAccountDetails() throws {
    let date = Date(timeIntervalSince1970: 1)
    let a = entry(name: "private.pdf", startedAt: date)
    let b = entry(name: "different.md", accountID: "second", startedAt: date)
    let first = try XCTUnwrap(TransferDiagnostic.recent([a], for: "account").first)
    XCTAssertEqual(first, TransferDiagnostic.recent([b], for: "second").first)
    XCTAssertEqual(first.direction, .download)
    XCTAssertEqual(first.status, .completed)
    XCTAssertFalse(first.nameConflict)
  }

  func testDiagnosticDoesNotMistakeAnInterruptedUploadForANameConflict() throws {
    var transfer = entry(status: .failed, direction: .upload)
    transfer.uploadFailure = .occupiedDestination
    let conflict = try XCTUnwrap(TransferDiagnostic.recent([transfer], for: "account").first)
    XCTAssertTrue(conflict.nameConflict)
    transfer.status = .interrupted
    let interrupted = try XCTUnwrap(TransferDiagnostic.recent([transfer], for: "account").first)
    XCTAssertFalse(interrupted.nameConflict)
    XCTAssertEqual(interrupted.status, .interrupted)
  }

  private func entry(
    name: String = "notes.txt", accountID: String = "account",
    status: TransferEntry.Status = .completed,
    direction: TransferEntry.Direction = .download, startedAt: Date = Date(), mime: String? = nil
  ) -> TransferEntry {
    let url = URL(string: "https://cloud.example.invalid/dav/")!
    return TransferEntry(
      id: "transfer", accountID: accountID,
      item: CloudItem(
        id: "item", name: name, url: url, isFolder: false, size: 10, modifiedAt: nil, etag: nil,
        listedContentType: mime),
      space: CloudSpace(id: "space", name: "Personal", davRoot: url, rootItemID: "root"),
      startedAt: startedAt, status: status, received: 0, direction: direction)
  }
}
