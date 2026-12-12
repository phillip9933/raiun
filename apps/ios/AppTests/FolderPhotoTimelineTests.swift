import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderPhotoTimelineTests: XCTestCase {
  func testKnownDaysAndPhotosAreNewestFirstWithBadDatesLast() {
    let early = instant("2026-12-12T02:00:00Z")
    let newest = instant("2026-12-12T18:12:00Z")
    let older = instant("2026-12-11T18:12:00Z")
    let items = [
      photo("unknown.jpg"), photo("early.jpg", modified: early),
      photo("older.jpg", modified: older), photo("new.jpg", modified: newest),
      photo("same-date.jpg", modified: newest),
      photo("unix-zero.jpg", modified: Date(timeIntervalSince1970: 0)),
      photo("negative.jpg", modified: Date(timeIntervalSince1970: -1)),
      photo("infinite.jpg", modified: Date(timeIntervalSince1970: .infinity)),
    ]
    let groups = grouped(items)
    XCTAssertEqual(
      groups.map(\.date), [instant("2026-12-12T00:00:00Z"), instant("2026-12-11T00:00:00Z"), nil])
    XCTAssertEqual(
      names(groups),
      [
        ["new.jpg", "same-date.jpg", "early.jpg"], ["older.jpg"],
        ["unknown.jpg", "unix-zero.jpg", "negative.jpg", "infinite.jpg"],
      ])
  }

  func testGroupingUsesTheLocalDayRatherThanUTCOrCaptureDate() {
    let before = photo(
      "before.jpg", modified: instant("2026-12-11T23:55:00Z"),
      created: instant("2026-12-10T12:00:00Z"))
    let after = photo(
      "after.jpg", modified: instant("2026-12-12T00:05:00Z"),
      created: instant("2026-12-13T12:00:00Z"))
    XCTAssertEqual(names(grouped([before, after])), [["after.jpg"], ["before.jpg"]])
    let tokyo = grouped([before, after], zone: "Asia/Tokyo")
    XCTAssertEqual(names(tokyo), [["after.jpg", "before.jpg"]])
    XCTAssertEqual(tokyo.first?.date, instant("2026-12-11T15:00:00Z"))
    let california = grouped([before, after], zone: "America/Los_Angeles")
    XCTAssertEqual(names(california), [["after.jpg", "before.jpg"]])
    XCTAssertEqual(california.first?.date, instant("2026-12-11T08:00:00Z"))
  }

  func testScopeDoesNotExposeEncryptedFoldersVideosOrUnclassifiedItems() {
    let candidates = [
      photo("not-a-photo.jpg", mediaType: "video/mp4"),
      photo("no-reported-type.jpg", mediaType: nil),
      photo("malformed-type.jpg", mediaType: ";image/jpeg"),
      photo("folder", directory: true), photo("encrypted.jpg", encrypted: true),
      photo("nested.jpg", parent: "example%2EVaUlT"),
      photo("encrypted.VAULT", pathName: "photo.jpg"),
      photo(".hidden.jpg"), photo("listed-no-suffix", mediaType: " Image/JPEG; charset=utf-8 "),
    ]
    XCTAssertEqual(names(grouped(candidates)), [["listed-no-suffix"]])
    XCTAssertEqual(
      names(grouped(candidates, display: BrowserFileDisplay(showHidden: true))),
      [[".hidden.jpg", "listed-no-suffix"]])
    XCTAssertTrue(grouped(Array(candidates.dropLast(2))).isEmpty)
  }

  func testMediaTimelineAddsOnlyVisibleOrdinaryVideosInDateOrder() {
    let movie = photo(
      "recording", modified: instant("2026-12-12T14:00:00Z"), mediaType: " ViDeO/MP4; codecs=avc1 ")
    let still = photo("still.jpg", modified: instant("2026-12-12T08:00:00Z"))
    let candidates = [
      still, movie, photo(".hidden.mp4", mediaType: "video/mp4"),
      photo("encrypted.mp4", mediaType: "video/mp4", encrypted: true),
      photo("nested.mp4", mediaType: "video/mp4", parent: "example.vault"),
      photo("folder", mediaType: "video/mp4", directory: true),
      photo("audio.mp4", mediaType: "audio/mp4"), photo("unclassified.mp4", mediaType: nil),
      photo("malformed.mp4", mediaType: ";video/mp4"),
    ]
    XCTAssertTrue(FolderPhotoTimelineDay.isVideo(movie))
    XCTAssertFalse(FolderPhotoTimelineDay.isVideo(still))
    XCTAssertEqual(names(grouped(candidates)), [["still.jpg"]])
    XCTAssertEqual(names(grouped(candidates, includeVideos: true)), [["recording", "still.jpg"]])
    XCTAssertEqual(
      names(
        grouped(candidates, display: BrowserFileDisplay(showHidden: true), includeVideos: true)),
      [["recording", "still.jpg"], [".hidden.mp4"]])
  }

  private func grouped(
    _ items: [CloudItem], zone: String = "UTC", display: BrowserFileDisplay = BrowserFileDisplay(),
    includeVideos: Bool = false
  ) -> [FolderPhotoTimelineDay] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return FolderPhotoTimelineDay.grouped(
      items, display: display, calendar: calendar, includeVideos: includeVideos)
  }

  private func names(_ days: [FolderPhotoTimelineDay]) -> [[String]] {
    days.map { $0.photos.map(\.item.name) }
  }

  private func instant(_ text: String) -> Date {
    ISO8601DateFormatter().date(from: text)!
  }

  private func photo(
    _ name: String, modified: Date? = nil, created: Date? = nil, mediaType: String? = "image/jpeg",
    parent: String = "folder", pathName: String? = nil, directory: Bool = false,
    encrypted: Bool = false
  ) -> CloudItem {
    let parent = URL(string: "https://example.invalid/dav/spaces/box/\(parent)/")!
    return CloudItem(
      id: name, name: name,
      url: parent.appendingPathComponent(pathName ?? name, isDirectory: directory),
      isFolder: directory, size: nil, modifiedAt: modified, etag: nil,
      isEncryptedBoundary: encrypted, listedContentType: mediaType, listedCreationDate: created)
  }
}
