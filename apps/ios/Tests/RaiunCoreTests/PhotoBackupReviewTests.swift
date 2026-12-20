import Foundation
import XCTest

@testable import RaiunCore

final class PhotoBackupReviewTests: XCTestCase {
  private let account = CloudAccount(
    id: "account", server: URL(string: "https://cloud.example.test")!, displayName: "Account")
  private let space = CloudSpace(
    id: "space", name: "Space", davRoot: URL(string: "https://cloud.example.test/dav/spaces/id")!,
    rootItemID: "root")

  func testLimitedReviewKeepsBothLivePhotoOriginalsAndSkipsEdits() throws {
    let asset = PhotoBackupAsset(
      identifier: "live", media: .photo, livePhoto: true, created: nil,
      resources: [
        resource("edited.jpg", kind: .other),
        resource("original.mov", kind: .pairedVideo),
        resource("original.jpg"),
      ])
    let review = try plan([asset], access: .limited)

    XCTAssertEqual(review.access, .limited)
    XCTAssertEqual(review.accountID, account.id)
    XCTAssertEqual(review.space, space)
    XCTAssertEqual(review.examinedAssets, 1)
    XCTAssertTrue(review.rejected.isEmpty)
    XCTAssertEqual(review.candidates.map(\.resource.kind), [.photo, .pairedVideo])
    XCTAssertEqual(
      review.candidates.map(\.destination.path),
      [
        "/dav/spaces/id/backup/Undated/original.jpg",
        "/dav/spaces/id/backup/Undated/original.mov",
      ])
    XCTAssertTrue(review.candidates.allSatisfy { $0.knownByteCount == nil && $0.usesUndatedFolder })
    XCTAssertFalse(String(reflecting: review).contains("original.jpg"))
  }

  func testRejectsIncompleteAmbiguousAndUnsafeAssets() throws {
    let review = try plan([
      PhotoBackupAsset(
        identifier: "incomplete", media: .photo, livePhoto: true, created: nil,
        resources: [resource("live.jpg")]),
      PhotoBackupAsset(
        identifier: "ambiguous", media: .video, created: nil,
        resources: [resource("one.mov", kind: .video), resource("two.mov", kind: .video)]),
      photo("unsafe", filename: "%2funsafe.jpg"),
    ])

    XCTAssertEqual(review.access, .full)
    XCTAssertTrue(review.candidates.isEmpty)
    XCTAssertEqual(review.rejected.map(\.assetIdentifier), ["ambiguous", "incomplete", "unsafe"])
    XCTAssertEqual(
      review.rejected.map(\.issue), [.ambiguousOriginal, .missingOriginal, .unsafeMetadata])
  }

  func testRefusesUnapprovedAccessAndDestinationEvenForEmptyLibrary() throws {
    for access in [PhotoBackupAccess.notDetermined, .denied, .restricted] {
      XCTAssertThrowsError(try plan([], access: access)) {
        XCTAssertEqual($0 as? PhotoBackupReviewError, .permission)
      }
    }
    let otherSpace = try XCTUnwrap(URL(string: "https://cloud.example.test/dav/spaces/other"))
    XCTAssertThrowsError(try plan([], destination: otherSpace)) {
      XCTAssertEqual($0 as? CloudError, .invalidEndpoint)
    }
    XCTAssertTrue(try plan([]).candidates.isEmpty)
  }

  func testRefusesDuplicateDestinationsAndFileFolderConflicts() throws {
    let duplicates = [photo("a", filename: "same.jpg"), photo("b", filename: "same.jpg")]
    XCTAssertThrowsError(try plan(duplicates)) {
      XCTAssertEqual($0 as? PhotoBackupReviewError, .destinationConflict)
    }
    let undated = photo("a", filename: "2024")
    let dated = PhotoBackupAsset(
      identifier: "b", media: .photo, created: Date(timeIntervalSince1970: 1_704_067_200),
      resources: [resource("dated.jpg")])
    XCTAssertThrowsError(try plan([undated, dated], dateOrganization: "Undated/[YYYY]")) {
      XCTAssertEqual($0 as? PhotoBackupReviewError, .destinationConflict)
    }
  }

  func testRefusesAnOversizedInventoryRatherThanReturningAPartialPlan() throws {
    let assets = (0...PhotoBackupReview.maximumAssets).map {
      photo("asset-\($0)", filename: "\($0).jpg")
    }
    XCTAssertThrowsError(try plan(assets)) {
      XCTAssertEqual($0 as? PhotoBackupReviewError, .limit)
    }
  }

  func testNewFilesUsesExplicitIdentityBaselineRegardlessOfCreationDate() throws {
    let baseline = try PhotoBackupBaseline(identifiers: ["existing"], mediaType: .photos)
    let old = Date(timeIntervalSince1970: 1)
    let assets = ["existing", "old-import"].map {
      PhotoBackupAsset(
        identifier: $0, media: .photo, created: old,
        resources: [resource("\($0).jpg")])
    }
    let review = try PhotoBackupReview.plan(
      assets, access: .full, account: account, space: space,
      destination: space.davRoot.appendingPathComponent("backup"), timeZone: .gmt,
      initialBackup: .newFilesOnly, baseline: baseline)
    XCTAssertEqual(review.initialBackup, .newFilesOnly)
    XCTAssertEqual(review.candidates.map(\.assetIdentifier), ["old-import"])
    let encoded = try JSONEncoder().encode(baseline)
    XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("existing"))
    XCTAssertEqual(try JSONDecoder().decode(PhotoBackupBaseline.self, from: encoded), baseline)
  }

  func testNewFilesRequiresBaselineAndRejectsInvalidBaseline() throws {
    XCTAssertThrowsError(
      try PhotoBackupReview.plan(
        [], access: .full, account: account, space: space,
        destination: space.davRoot.appendingPathComponent("backup"), timeZone: .gmt,
        initialBackup: .newFilesOnly))
    XCTAssertThrowsError(
      try PhotoBackupBaseline(identifiers: ["same", "same"], mediaType: .photos))
    XCTAssertThrowsError(
      try PhotoBackupBaseline(
        identifiers: Array(repeating: "x", count: PhotoBackupBaseline.maximumAssets + 1),
        mediaType: .photos))
    let malformed = Data(#"{"mediaType":"IMAGE","hashes":["not-a-hash"]}"#.utf8)
    XCTAssertThrowsError(try JSONDecoder().decode(PhotoBackupBaseline.self, from: malformed))
  }

  func testLimitedPhotosAndDifferentMediaCannotUseSavedStartingPoint() throws {
    let baseline = try PhotoBackupBaseline(identifiers: [], mediaType: .videos)
    for access in [PhotoBackupAccess.full, .limited] {
      XCTAssertThrowsError(
        try PhotoBackupReview.plan(
          [photo("new", filename: "new.jpg")], access: access, account: account, space: space,
          destination: space.davRoot.appendingPathComponent("backup"), timeZone: .gmt,
          initialBackup: .newFilesOnly, baseline: baseline)
      ) {
        XCTAssertEqual(
          $0 as? PhotoBackupReviewError, access == .full ? .invalidMetadata : .permission)
      }
    }
  }

  private func plan(
    _ assets: [PhotoBackupAsset], access: PhotoBackupAccess = .full, destination: URL? = nil,
    dateOrganization: String = "YEAR_MONTH"
  ) throws -> PhotoBackupReview {
    try PhotoBackupReview.plan(
      assets, access: access, account: account, space: space,
      destination: destination ?? space.davRoot.appendingPathComponent("backup"),
      dateOrganization: dateOrganization, timeZone: XCTUnwrap(TimeZone(secondsFromGMT: 0)))
  }

  private func photo(_ id: String, filename: String) -> PhotoBackupAsset {
    PhotoBackupAsset(identifier: id, media: .photo, created: nil, resources: [resource(filename)])
  }

  private func resource(
    _ filename: String, kind: PhotoBackupResourceKind = .photo
  ) -> PhotoBackupResource {
    PhotoBackupResource(kind: kind, filename: filename, typeIdentifier: "public.data")
  }
}
