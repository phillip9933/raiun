import Foundation
import XCTest

@testable import Raiun
@testable import RaiunCore

final class RecentSavedCopyTests: XCTestCase {
  func testSelectsOnlyOneExactOrdinarySavedResourceForCurrentAccount() {
    let account = account(id: "account")
    let locator = locator(accountID: "account")
    let exact = record(account: "account")
    let sameName = record(account: "account", id: "another-id")
    let otherAccount = record(account: "another")
    let folder = record(account: "account", folder: true)
    let encrypted = record(account: "account", encrypted: true)

    XCTAssertEqual(
      RecentSavedCopy.uniqueRecord(
        for: locator, account: account,
        records: [sameName, otherAccount, folder, encrypted, exact]), exact)
    XCTAssertNil(
      RecentSavedCopy.uniqueRecord(
        for: locator, account: account, records: [exact, exact]))
    XCTAssertNil(
      RecentSavedCopy.uniqueRecord(for: locator, account: account, records: [sameName]))
    XCTAssertNil(
      RecentSavedCopy.uniqueRecord(
        for: locator, account: self.account(id: "different"), records: [exact]))
    XCTAssertNil(
      RecentSavedCopy.uniqueRecord(
        for: locator, account: self.account(server: "https://other.example.invalid"),
        records: [exact]))
  }

  func testThumbnailRequiresUniqueCurrentHistoryAndSavedMedia() {
    let owner = account()
    for name in ["photo.png", "clip.mp4"] {
      let entry = locator(name: name)
      let saved = record(account: owner.id, name: name)
      func match(_ entries: [RecentFileLocator], _ records: [OfflineRecord]) -> OfflineRecord? {
        RecentSavedCopy.thumbnailRecord(
          for: entry, among: entries, account: owner, records: records)
      }
      XCTAssertEqual(match([entry], [saved]), saved)
      XCTAssertNil(match([], [saved]))
      XCTAssertNil(match([entry, entry], [saved]))
      XCTAssertNil(match([entry], []))
      XCTAssertNil(match([entry], [saved, saved]))
      XCTAssertNil(match([entry], [record(account: "other", name: name)]))
      XCTAssertNil(match([entry], [record(account: owner.id, encrypted: true, name: name)]))
    }
    let text = locator()
    XCTAssertNil(
      RecentSavedCopy.thumbnailRecord(
        for: text, among: [text], account: owner, records: [record(account: owner.id)]))
  }

  func testContinuedMembershipIgnoresOnlyOpenedAt() {
    let original = locator(openedAt: Date(timeIntervalSince1970: 1))
    let refreshed = locator(openedAt: Date(timeIntervalSince1970: 2))

    XCTAssertFalse(original == refreshed)
    XCTAssertTrue(RecentSavedCopy.remainsCurrent(original, among: [refreshed]))
    XCTAssertFalse(RecentSavedCopy.remainsCurrent(original, among: []))
    XCTAssertFalse(RecentSavedCopy.remainsCurrent(original, among: [refreshed, refreshed]))
  }

  func testOpaqueIdentityFieldsUseExactUTF8Bytes() {
    let composed = "caf\u{e9}"
    let decomposed = "cafe\u{301}"
    XCTAssertEqual(composed, decomposed)
    let base = locator(resourceID: composed)
    let alias = locator(resourceID: decomposed)

    XCTAssertFalse(RecentSavedCopy.sameResource(base, alias))
    XCTAssertFalse(RecentSavedCopy.remainsCurrent(base, among: [alias]))
  }

  private func account(
    id: String = "account", server: String = "https://cloud.example.invalid"
  ) -> SavedAccount {
    SavedAccount(
      id: id, server: URL(string: server)!, username: "test", displayName: "Test")
  }

  private func locator(
    accountID: String = "account", resourceID: String = "item-id",
    openedAt: Date = Date(timeIntervalSince1970: 1), name: String = "item.txt"
  ) -> RecentFileLocator {
    RecentFileLocator(
      accountID: accountID, server: URL(string: "https://cloud.example.invalid")!,
      spaceID: "personal", resourceID: resourceID,
      url: URL(string: "https://cloud.example.invalid/dav/")!.appendingPathComponent(name),
      name: name,
      openedAt: openedAt)
  }

  private func record(
    account: String, id: String = "item-id", folder: Bool = false, encrypted: Bool = false,
    name: String = "item.txt"
  ) -> OfflineRecord {
    let item = CloudItem(
      id: id, name: name,
      url: URL(string: "https://cloud.example.invalid/dav/")!.appendingPathComponent(name),
      isFolder: folder, size: 4096, modifiedAt: nil, etag: "\"etag\"",
      isEncryptedBoundary: encrypted)
    return OfflineRecord(accountID: account, item: item, spaceID: "personal")
  }
}
