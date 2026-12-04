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

  func testDeniedReviewDoesNotPromptOrFetch() throws {
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { .denied },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: {
          XCTFail("Denied review must not fetch")
          return []
        }
      )
    )
    XCTAssertEqual(reader.statusWithoutPrompt(), .denied)
    XCTAssertThrowsError(try review(reader)) {
      XCTAssertEqual($0 as? PhotoBackupReviewError, .permission)
    }
  }

  func testExplicitRequestCanReturnLimitedWithoutEnumeratingAssets() async throws {
    var status = PhotoBackupAccess.notDetermined
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { status },
        request: { status = .limited },
        fetch: {
          XCTFail("Requesting permission must not fetch")
          return []
        }
      )
    )
    XCTAssertEqual(reader.statusWithoutPrompt(), .notDetermined)
    let access = try await reader.requestAuthorizationFromUserAction { true }
    XCTAssertEqual(access, .limited)
  }

  func testReviewRefusesResultIfPhotosAccessChangesDuringFetch() throws {
    var status = PhotoBackupAccess.full
    let reader = PhotoBackupMetadataReader(
      services: PhotoBackupMetadataServices(
        status: { status },
        request: { XCTFail("Review must not request Photos permission") },
        fetch: {
          status = .limited
          return []
        }
      )
    )
    XCTAssertThrowsError(try review(reader)) {
      XCTAssertEqual($0 as? PhotoBackupMetadataReader.Failure, .unavailable)
    }
  }

  private func review(_ reader: PhotoBackupMetadataReader) throws -> PhotoBackupReview {
    try reader.reviewFromUserAction(
      account: account, space: space, destination: space.davRoot, dateOrganization: "NONE",
      timeZone: XCTUnwrap(TimeZone(secondsFromGMT: 0)), current: { true })
  }
}
