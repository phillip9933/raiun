import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
final class PhotoBackupMetadataReaderTests: XCTestCase {
  private let account = CloudAccount(
    id: "account", server: URL(string: "https://cloud.example.test")!, displayName: "Account")
  private let space = CloudSpace(
    id: "space", name: "Space", davRoot: URL(string: "https://cloud.example.test/dav/spaces/id")!,
    rootItemID: "root")

  func testDeniedReviewDoesNotPromptOrFetch() async throws {
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .denied },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, _ in
          XCTFail("Denied review must not fetch")
          return []
        }
      )
    )
    XCTAssertEqual(reader.statusWithoutPrompt(), .denied)
    do {
      _ = try await review(reader)
      XCTFail("Denied review returned a result")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
  }

  func testExplicitRequestCanReturnLimitedWithoutEnumeratingAssets() async throws {
    var status = PhotoBackupAccess.notDetermined
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { status },
        request: { status = .limited },
        fetch: { _, _, _ in
          XCTFail("Requesting permission must not fetch")
          return []
        }
      )
    )
    XCTAssertEqual(reader.statusWithoutPrompt(), .notDetermined)
    let access = try await reader.requestAuthorizationFromUserAction { true }
    XCTAssertEqual(access, .limited)
  }

  func testReviewRefusesResultIfPhotosAccessChangesDuringFetch() async throws {
    var checkedStatus = false
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: {
          defer { checkedStatus = true }
          return checkedStatus ? .limited : .full
        },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, _ in [] }
      )
    )
    do {
      _ = try await review(reader)
      XCTFail("Review admitted the old Photos grant")
    } catch {
      XCTAssertEqual(error as? PhotoBackupMetadataReader.Failure, .unavailable)
    }
  }

  func testReviewSendsSelectedDateWindowAndGrantToProvider() async throws {
    let expected = try makeWindow()
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .limited },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { window, access, mediaType in
          XCTAssertEqual(window, expected)
          XCTAssertEqual(access, .limited)
          XCTAssertEqual(mediaType, .allFiles)
          return []
        }
      )
    )
    let result = try await review(reader)
    XCTAssertEqual(result.access, .limited)
    XCTAssertEqual(result.examinedAssets, 0)
  }

  func testReviewRefusesResultAfterDestinationGenerationChanges() async throws {
    var checkedCurrent = false
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .full },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, _ in [] }
      )
    )
    do {
      _ = try await review(reader) {
        defer { checkedCurrent = true }
        return !checkedCurrent
      }
      XCTFail("Review returned results after the destination changed")
    } catch {
      XCTAssertEqual(error as? PhotoBackupMetadataReader.Failure, .unavailable)
    }
  }

  func testReviewFiltersNonselectedMediaBeforePlanningAndSupportsRootDestination() async throws {
    let date = Date(timeIntervalSince1970: 1_704_067_200)
    let photo = PhotoBackupAsset(
      identifier: "selected-photo", media: .photo, created: date,
      resources: [
        PhotoBackupResource(kind: .photo, filename: "photo.jpg", typeIdentifier: "public.jpeg")
      ])
    let video = PhotoBackupAsset(
      identifier: "excluded-video", media: .video, created: date,
      resources: [
        PhotoBackupResource(
          kind: .video, filename: "video.mov", typeIdentifier: "com.apple.quicktime-movie")
      ])
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .full },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, mediaType in
          XCTAssertEqual(mediaType, .photos)
          // The reader boundary also excludes unexpected provider results before planning.
          return [photo, video]
        }
      )
    )

    let result = try await review(reader, mediaType: .photos, dateOrganization: "NONE")

    XCTAssertEqual(result.examinedAssets, 1)
    XCTAssertEqual(result.candidates.map(\.assetIdentifier), ["selected-photo"])
    XCTAssertEqual(
      result.candidates.first?.destination, space.davRoot.appendingPathComponent("photo.jpg"))
  }

  func testInclusiveCalendarDaysAcrossDaylightSavingAndWindowLimit() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
    let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7)))
    let last = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: first))
    let window = try XCTUnwrap(
      PhotoBackupDateWindow(from: first, through: last, calendar: calendar))
    XCTAssertEqual(window.interval.start, first)
    XCTAssertEqual(window.interval.duration, 47 * 60 * 60)

    let day31 = try XCTUnwrap(calendar.date(byAdding: .day, value: 30, to: first))
    let day32 = try XCTUnwrap(calendar.date(byAdding: .day, value: 31, to: first))
    XCTAssertNotNil(PhotoBackupDateWindow(from: first, through: day31, calendar: calendar))
    XCTAssertNil(PhotoBackupDateWindow(from: first, through: day32, calendar: calendar))
    XCTAssertNil(PhotoBackupDateWindow(from: last, through: first, calendar: calendar))
  }

  private func makeWindow() throws -> PhotoBackupDateWindow {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let selected = Date(timeIntervalSince1970: 1_704_067_200)
    return try XCTUnwrap(
      PhotoBackupDateWindow(from: selected, through: selected, calendar: calendar))
  }

  private func review(
    _ reader: PhotoBackupMetadataReader, mediaType: FolderBackupMediaType = .allFiles,
    dateOrganization: String = "YEAR_MONTH", current: @MainActor () -> Bool = { true }
  ) async throws -> PhotoBackupReview {
    try await reader.reviewFromUserAction(
      account: account, space: space, destination: space.davRoot, window: makeWindow(),
      timeZone: XCTUnwrap(TimeZone(secondsFromGMT: 0)), mediaType: mediaType,
      dateOrganization: dateOrganization, current: current)
  }
}
