import Foundation
import XCTest

@testable import RaiunCore

final class FolderBackupMediaTypeTests: XCTestCase {
  func testAndroidCompatibleMIMEFamiliesWithoutFilenameFallback() {
    for type in ["image/jpeg", "image/heic", "image/svg+xml"] {
      XCTAssertTrue(FolderBackupMediaType.photos.includes(contentType: type))
      XCTAssertFalse(FolderBackupMediaType.videos.includes(contentType: type))
    }
    for type in ["video/mp4", "video/quicktime"] {
      XCTAssertTrue(FolderBackupMediaType.videos.includes(contentType: type))
      XCTAssertFalse(FolderBackupMediaType.photos.includes(contentType: type))
    }
    for type in [
      nil, "", "application/octet-stream", "text/plain", "audio/mpeg", "IMAGE/jpeg", " image/png",
    ] as [String?] {
      XCTAssertTrue(FolderBackupMediaType.allFiles.includes(contentType: type))
      XCTAssertFalse(FolderBackupMediaType.photos.includes(contentType: type))
      XCTAssertFalse(FolderBackupMediaType.videos.includes(contentType: type))
    }
  }

  func testLegacyProfileDefaultsToAllButExplicitUnknownOrNullFilterIsRejected() throws {
    let original = try profile(.videos)
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    object.removeValue(forKey: "mediaType")
    object.removeValue(forKey: "unmeteredOnly")
    let oldBytes = try JSONSerialization.data(withJSONObject: object)
    let restored = try JSONDecoder().decode(FolderBackupProfile.self, from: oldBytes)
    XCTAssertEqual(restored.mediaType, .allFiles)
    XCTAssertFalse(restored.unmeteredOnly)
    XCTAssertEqual(restored.destination, original.destination)
    XCTAssertEqual(restored.destinationItemID, original.destinationItemID)
    XCTAssertEqual(restored.exclusions, original.exclusions)
    XCTAssertEqual(restored.timeZoneIdentifier, original.timeZoneIdentifier)
    for value in [NSNull(), "OTHER", 1] as [Any] {
      object["mediaType"] = value
      let bytes = try JSONSerialization.data(withJSONObject: object)
      XCTAssertThrowsError(try JSONDecoder().decode(FolderBackupProfile.self, from: bytes))
    }
  }

  func testUnmeteredPreferenceSurvivesProfileEditsAndRejectsMalformedValues() throws {
    let original = try profile(.allFiles).withUnmeteredOnly(true)
    XCTAssertTrue(original.unmeteredOnly)
    XCTAssertTrue(original.needsReview)
    XCTAssertTrue(original.withPaused(true).unmeteredOnly)
    XCTAssertTrue(original.confirmingDestination(itemID: "fresh-folder").unmeteredOnly)
    XCTAssertTrue(original.withMediaType(.photos).unmeteredOnly)
    XCTAssertTrue(try original.withExclusions("*.tmp").unmeteredOnly)
    XCTAssertTrue(try original.withDateOrganization("[YYYY]").unmeteredOnly)

    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    for value in [NSNull(), "yes", 1] as [Any] {
      object["unmeteredOnly"] = value
      let bytes = try JSONSerialization.data(withJSONObject: object)
      XCTAssertThrowsError(try JSONDecoder().decode(FolderBackupProfile.self, from: bytes))
    }
  }

  func testFilterChangesPreserveProtectedSourceAndOptionsButRequireReview() throws {
    let original = try profile(.allFiles).withPaused(true)
    let changed = original.withMediaType(.photos)
    XCTAssertEqual(changed.mediaType, .photos)
    XCTAssertTrue(changed.needsReview)
    XCTAssertTrue(changed.paused)
    XCTAssertEqual(changed.id, original.id)
    XCTAssertEqual(changed.destination, original.destination)
    XCTAssertEqual(changed.destinationItemID, original.destinationItemID)
    XCTAssertEqual(changed.space, original.space)
    XCTAssertEqual(changed.exclusions, original.exclusions)
    XCTAssertEqual(changed.dateOrganization, original.dateOrganization)
    XCTAssertEqual(changed.timeZoneIdentifier, original.timeZoneIdentifier)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    XCTAssertEqual(try encoder.encode(changed.source), try encoder.encode(original.source))
    XCTAssertFalse(original.withMediaType(.allFiles).needsReview)
    XCTAssertEqual(changed.withPaused(false).mediaType, .photos)
    XCTAssertEqual(changed.confirmingDestination(itemID: "fresh-folder").mediaType, .photos)
    XCTAssertEqual(try changed.withExclusions("*.tmp").mediaType, .photos)
  }

  func testPreparationFiltersBeforeDatePlanningAndKeepsExclusionAndSpecialCountsSeparate() throws {
    let inventory = FolderBackupInventory(
      files: [
        FolderBackupFile(
          relativePath: ["Camera", "picture.bin"], size: 1, lastModified: nil,
          contentType: "image/heic"),
        FolderBackupFile(
          relativePath: ["vector.svg"], size: 2, lastModified: nil, contentType: "image/svg+xml"),
        FolderBackupFile(
          relativePath: ["clip.jpg"], size: 3, lastModified: nil, contentType: "video/mp4"),
        FolderBackupFile(relativePath: ["unknown.jpg"], size: 4, lastModified: nil),
        FolderBackupFile(
          relativePath: ["notes.jpg"], size: 5, lastModified: nil, contentType: "text/plain"),
      ], excludedEntries: 3, skippedSpecialEntries: 1)
    let images = try FolderBackupPreparation.plan(
      inventory, profile: profile(.photos), account: account)
    XCTAssertEqual(
      images.candidates.map { $0.source.relativePath.last }, ["picture.bin", "vector.svg"])
    XCTAssertEqual(images.filteredFiles, 3)
    XCTAssertEqual(images.excludedEntries, 3)
    XCTAssertEqual(images.skippedSpecialEntries, 1)
    XCTAssertTrue(images.candidates.allSatisfy(\.usesUndatedFolder))
    let videos = try FolderBackupPreparation.plan(
      inventory, profile: profile(.videos), account: account)
    XCTAssertEqual(videos.candidates.map { $0.source.relativePath.last }, ["clip.jpg"])
    XCTAssertEqual(videos.filteredFiles, 4)
    let all = try FolderBackupPreparation.plan(
      inventory, profile: profile(.allFiles), account: account)
    XCTAssertEqual(all.candidates.count, 5)
    XCTAssertEqual(all.filteredFiles, 0)
  }

  private var account: CloudAccount {
    CloudAccount(
      id: "11111111-1111-1111-1111-111111111111",
      server: URL(string: "https://backup.example.invalid")!, displayName: "Synthetic")
  }

  private func profile(_ mediaType: FolderBackupMediaType) throws -> FolderBackupProfile {
    let sourceBytes = try JSONSerialization.data(withJSONObject: [
      "version": 1, "accountID": account.id, "server": account.server.absoluteString,
      "bookmark": Data([1]).base64EncodedString(),
    ])
    let source = try JSONDecoder().decode(FolderBackupSource.self, from: sourceBytes)
    let space = CloudSpace(
      id: "personal", name: "Personal",
      davRoot: account.server.appendingPathComponent("dav/spaces/root"), rootItemID: "root")
    return FolderBackupProfile(
      name: "Synthetic", source: source, space: space,
      destination: space.davRoot.appendingPathComponent("Backup"),
      destinationItemID: "backup-folder", exclusions: "Cache/", dateOrganization: "YEAR_MONTH",
      timeZoneIdentifier: "UTC", mediaType: mediaType)
  }
}
