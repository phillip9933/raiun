import Foundation
import XCTest

@testable import RaiunCore

final class PhotoBackupSchedulePageTests: XCTestCase {
  func testReviewNavigationEndsAfterTheLastAsset() throws {
    for count in [0, 8, 9, 16, 17] {
      var cursor: PhotoBackupPageCursor?
      var seen = Set<Int>()
      repeat {
        let page = try PhotoBackupSchedulePage.window(count: count, after: cursor, baseline: nil) {
          "photo-\($0)"
        }
        for row in page.rows { XCTAssertTrue(seen.insert(row.index).inserted) }
        XCTAssertEqual(page.hasMore, seen.count < count)
        guard page.hasMore else { break }
        let next = try XCTUnwrap(page.rows.last?.cursor)
        if next == cursor { return XCTFail("Cursor did not advance") }
        cursor = next
      } while seen.count < count
      XCTAssertEqual(seen, Set(0..<count))
    }
  }

  func testOverFiveHundredAssetsUseStablePagesAndWrapToAdmitInsertedEarlierIDs() throws {
    let excluded = (0..<18).map { "baseline-\($0)" }
    let initial = (0..<613).map { "old-\($0)" }
    var inventory = initial + excluded
    let baseline = try PhotoBackupBaseline(identifiers: excluded, mediaType: .photos)
    var mark: PhotoBackupPageCursor?
    var seen = Set<String>()
    for _ in 0..<25 {
      let prefix = try PhotoBackupSchedulePage.select(
        count: inventory.count, after: mark, baseline: baseline
      ) { inventory[$0] }
      for row in prefix { XCTAssertTrue(seen.insert(inventory[row.index]).inserted) }
      mark = try XCTUnwrap(prefix.last?.cursor)
    }
    let before = try XCTUnwrap(mark)
    var cursor = before
    let new = (0..<100).map { "import-\($0)" }
    let earlier = try XCTUnwrap(new.first { try PhotoBackupPageCursor(identifier: $0) < before })
    let later = try XCTUnwrap(new.first { try PhotoBackupPageCursor(identifier: $0) > before })
    let removed = try XCTUnwrap(seen.first)
    seen.remove(removed)
    inventory.removeAll { $0 == removed }
    inventory.append(contentsOf: [earlier, later])
    inventory.reverse()
    var reachedWrap = false
    for _ in 0..<160 {
      let page = try PhotoBackupSchedulePage.select(
        count: inventory.count, after: cursor, baseline: baseline
      ) { inventory[$0] }
      let start = try XCTUnwrap(page.first)
      if start.cursor <= cursor { reachedWrap = true }
      XCTAssertTrue(Set(page.map { inventory[$0.index] }).isDisjoint(with: excluded))
      if !reachedWrap {
        XCTAssertTrue(seen.isDisjoint(with: page.map { inventory[$0.index] }))
      }
      seen.formUnion(page.map { inventory[$0.index] })
      cursor = try XCTUnwrap(page.last?.cursor)
      if seen.contains(earlier) && seen.contains(later) && reachedWrap { break }
    }
    XCTAssertTrue(reachedWrap)
    XCTAssertEqual(seen, Set(inventory).subtracting(excluded))
  }

  func testAbsoluteLimitAndDuplicateNoAliasInventoryRefusePartialPages() throws {
    XCTAssertThrowsError(
      try PhotoBackupSchedulePage.select(
        count: PhotoBackupSchedulePage.maximumInventoryAssets + 1, after: nil, baseline: nil
      ) { _ in
        XCTFail("Out-of-bounds inventory must not read asset identifiers")
        return "unused"
      }
    ) { XCTAssertEqual($0 as? PhotoBackupReviewError, .limit) }
    XCTAssertThrowsError(
      try PhotoBackupSchedulePage.select(count: 2, after: nil, baseline: nil) { _ in "duplicated" }
    ) { XCTAssertEqual($0 as? PhotoBackupReviewError, .invalidMetadata) }
  }

  func testLivePhotoComponentsStayTogetherUnderEightResourceBudget() throws {
    let assets = try records(8, live: true)
    let first = try plan(assets)
    XCTAssertEqual(first.review.candidates.count, 8)
    XCTAssertEqual(first.review.examinedAssets, 4)
    XCTAssertEqual(first.last, assets[3].cursor)
    let second = try plan(Array(assets.dropFirst(4)))
    XCTAssertEqual(second.review.examinedAssets, 4)
    XCTAssertEqual(second.last, assets.last?.cursor)
    XCTAssertEqual(first.review.candidates.count + second.review.candidates.count, 16)
    // Scheduled names are unique on upload, even if different assets have equal originals.
    XCTAssertEqual(Set(first.review.candidates.map(\.destination)).count, 2)
  }

  func testBadAssetDoesNotStarveOtherAssetsInPage() throws {
    let assets = try records(3, live: false)
    let unavailable = PhotoBackupSchedulePage.Asset(cursor: assets[1].cursor, metadata: nil)
    let review = try plan([assets[0], unavailable, assets[2]])
    XCTAssertTrue(review.needsReview)
    XCTAssertEqual(review.review.candidates.count, 2)
    XCTAssertEqual(review.last, assets.last?.cursor)
  }

  private func records(_ count: Int, live: Bool) throws -> [PhotoBackupSchedulePage.Asset] {
    try (0..<count).map {
      let id = "asset-\($0)"
      let resources: [PhotoBackupResource] = [
        .init(kind: .photo, filename: "image.jpg", typeIdentifier: "public.jpeg"),
        .init(
          kind: .pairedVideo, filename: "image.mov", typeIdentifier: "com.apple.quicktime-movie"),
      ]
      return PhotoBackupSchedulePage.Asset(
        cursor: try PhotoBackupPageCursor(identifier: id),
        metadata: PhotoBackupAsset(
          identifier: id, media: .photo, livePhoto: live,
          created: nil, resources: resources))
    }.sorted(by: { $0.cursor < $1.cursor })
  }

  private func plan(_ assets: [PhotoBackupSchedulePage.Asset]) throws -> ScheduledPhotoBackupReview
  {
    let server = URL(string: "https://photos.example.test")!
    let owner = CloudAccount(id: UUID().uuidString, server: server, displayName: "Test")
    let root = server.appendingPathComponent("dav/spaces/test/")
    return try PhotoBackupReview.planScheduledPage(
      assets, account: owner,
      space: CloudSpace(id: "test", name: "Test", davRoot: root, rootItemID: "root"),
      destination: root, dateOrganization: "NONE", timeZone: TimeZone(secondsFromGMT: 0)!,
      initialBackup: .allFiles, baseline: nil)
  }
}
