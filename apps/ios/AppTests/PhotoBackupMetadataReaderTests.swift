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

  func testScheduledCheckRejectsLimitedAccessWithoutPromptsOrReads() async throws {
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .limited },
        request: { XCTFail("Scheduled checks must not request permission") },
        fetch: { _, _, _ in
          XCTFail("Scheduled checks must not invoke a manual read")
          return []
        },
        fetchScheduledPage: { _, _, _, _ in
          XCTFail("Scheduled checks must not enumerate a partial library")
          return []
        }))
    let day = Date(timeIntervalSince1970: 1_767_225_600)
    let setup = PhotoBackupSetup(from: day, through: day, timeZoneIdentifier: "UTC")
    do {
      _ = try await reader.reviewScheduledPage(
        setup, account: account, space: space, destination: space.davRoot, after: nil,
        current: { true })
      XCTFail("Scheduled check used limited permission")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
  }

  func testScheduledCameraCheckUsesSavedBaselineWithoutPrompting() async throws {
    let baseline = try PhotoBackupBaseline(identifiers: ["before"], mediaType: .photos)
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .full },
        request: { XCTFail("Scheduled checks must not request permission") },
        fetch: { _, _, _ in
          XCTFail("New files only must use its saved baseline")
          return []
        },
        fetchScheduledPage: { window, received, mediaType, cursor in
          XCTAssertNil(window)
          XCTAssertEqual(received, baseline)
          XCTAssertEqual(mediaType, .photos)
          XCTAssertNil(cursor)
          return []
        }))
    let day = Date(timeIntervalSince1970: 1_767_225_600)
    let setup = PhotoBackupSetup(
      from: day, through: day, timeZoneIdentifier: "UTC", mediaType: .photos,
      initialBackup: .newFilesOnly, baseline: baseline)
    let result = try await reader.reviewScheduledPage(
      setup, account: account, space: space, destination: space.davRoot, after: nil,
      current: { true })
    XCTAssertEqual(result.review.examinedAssets, 0)
  }

  func testScheduledPageUsesExactWindowAndRejectsPermissionLostDuringFetch() async throws {
    let day = Date(timeIntervalSince1970: 1_767_225_600)
    let savedCursor = try PhotoBackupPageCursor(identifier: "checkpoint")
    let expectedEnd = day.addingTimeInterval(86_400)
    var reads = 0
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: {
          defer { reads += 1 }
          return reads == 0 ? .full : .limited
        },
        request: { XCTFail("Scheduled checks must not request permission") },
        fetch: { _, _, _ in
          XCTFail("A scheduled page must not use the manual fetch")
          return []
        },
        fetchScheduledPage: { window, baseline, kind, cursor in
          XCTAssertEqual(window?.interval, DateInterval(start: day, end: expectedEnd))
          XCTAssertNil(baseline)
          XCTAssertEqual(kind, .videos)
          XCTAssertEqual(cursor, savedCursor)
          return []
        }))
    let setup = PhotoBackupSetup(
      from: day, through: day, timeZoneIdentifier: "UTC", mediaType: .videos)
    do {
      _ = try await reader.reviewScheduledPage(
        setup, account: account, space: space, destination: space.davRoot, after: savedCursor,
        current: { true })
      XCTFail("Scheduled Photos page used a revoked grant")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
  }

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

  func testBaselineCaptureUsesInjectedProviderAndRejectsChangedAccess() async throws {
    var statusReads = 0
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: {
          statusReads += 1
          return statusReads == 1 ? .full : .limited
        },
        request: { XCTFail("Capture must not request Photos permission") },
        fetch: { _, _, _ in
          XCTFail("Capture must not use date fetch")
          return []
        },
        captureBaseline: { mediaType in
          XCTAssertEqual(mediaType, .photos)
          return try PhotoBackupBaseline(identifiers: ["existing"], mediaType: mediaType)
        }
      )
    )
    do {
      _ = try await reader.captureBaselineFromUserAction(mediaType: .photos) { true }
      XCTFail("Capture returned a baseline after access changed")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
  }

  func testBaselineCaptureAndNewReviewIncludeOlderImportsWithoutDateFetch() async throws {
    let oldDate = Date(timeIntervalSince1970: 1)
    let assets = ["existing", "old-import"].map {
      PhotoBackupAsset(
        identifier: $0, media: .photo, created: oldDate,
        resources: [
          PhotoBackupResource(kind: .photo, filename: "\($0).jpg", typeIdentifier: "public.jpeg")
        ])
    }
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .full },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, _ in
          XCTFail("New imports must not use a date window")
          return []
        },
        captureBaseline: { mediaType in
          try PhotoBackupBaseline(identifiers: ["existing"], mediaType: mediaType)
        },
        fetchNew: { baseline, mediaType in
          XCTAssertEqual(baseline.mediaType, mediaType)
          XCTAssertEqual(baseline.count, 1)
          return assets
        }
      )
    )
    let baseline = try await reader.captureBaselineFromUserAction(mediaType: .photos) { true }
    let result = try await reader.reviewFromUserAction(
      account: account, space: space, destination: space.davRoot, window: makeWindow(),
      timeZone: .gmt, mediaType: .photos, dateOrganization: "NONE",
      initialBackup: .newFilesOnly, baseline: baseline
    ) { true }
    XCTAssertEqual(result.initialBackup, .newFilesOnly)
    XCTAssertEqual(result.candidates.map(\.assetIdentifier), ["old-import"])
  }

  func testNewModeRequiresFullAccessAndMatchingBaselineBeforeFetch() async throws {
    let baseline = try PhotoBackupBaseline(identifiers: [], mediaType: .photos)
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .limited },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, _ in
          XCTFail("Unexpected date fetch")
          return []
        },
        captureBaseline: { _ in
          XCTFail("Limited access must not capture a baseline")
          throw PhotoBackupReviewError.permission
        },
        fetchNew: { _, _ in
          XCTFail("Limited access must not enumerate")
          return []
        }
      )
    )
    do {
      _ = try await reader.captureBaselineFromUserAction(mediaType: .photos) { true }
      XCTFail("Limited access captured a baseline")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
    do {
      _ = try await reader.reviewFromUserAction(
        account: account, space: space, destination: space.davRoot, window: makeWindow(),
        timeZone: .gmt, mediaType: .photos, initialBackup: .newFilesOnly, baseline: baseline
      ) { true }
      XCTFail("Limited access enumerated new files")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
  }

  func testOmittedNewHandlersFailClosed() async throws {
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .full }, request: {}, fetch: { _, _, _ in [] }))
    do {
      _ = try await reader.captureBaselineFromUserAction(mediaType: .photos) { true }
      XCTFail("Missing provider must not capture from live Photos")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
    let baseline = try PhotoBackupBaseline(identifiers: [], mediaType: .photos)
    do {
      _ = try await reader.reviewFromUserAction(
        account: account, space: space, destination: space.davRoot, window: makeWindow(),
        timeZone: .gmt, mediaType: .photos, initialBackup: .newFilesOnly, baseline: baseline
      ) { true }
      XCTFail("Missing provider must not enumerate live Photos")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
  }

  func testNewReviewRejectsChangedAccessAndMismatchedMedia() async throws {
    let baseline = try PhotoBackupBaseline(identifiers: [], mediaType: .photos)
    var statusReads = 0
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: {
          statusReads += 1
          return statusReads <= 2 ? .full : .limited
        },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: { _, _, _ in
          XCTFail("Unexpected date fetch")
          return []
        },
        fetchNew: { _, _ in [] }
      )
    )
    do {
      _ = try await reader.reviewFromUserAction(
        account: account, space: space, destination: space.davRoot, window: makeWindow(),
        timeZone: .gmt, mediaType: .videos, initialBackup: .newFilesOnly, baseline: baseline
      ) { true }
      XCTFail("Mismatched baseline was accepted")
    } catch {
      XCTAssertEqual(error as? PhotoBackupReviewError, .permission)
    }
    do {
      _ = try await reader.reviewFromUserAction(
        account: account, space: space, destination: space.davRoot, window: makeWindow(),
        timeZone: .gmt, mediaType: .photos, initialBackup: .newFilesOnly, baseline: baseline
      ) { true }
      XCTFail("Review returned results after Photos access changed")
    } catch {
      XCTAssertEqual(error as? PhotoBackupMetadataReader.Failure, .unavailable)
    }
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
