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
    openedAt: Date = Date(timeIntervalSince1970: 1)
  ) -> RecentFileLocator {
    RecentFileLocator(
      accountID: accountID, server: URL(string: "https://cloud.example.invalid")!,
      spaceID: "personal", resourceID: resourceID,
      url: URL(string: "https://cloud.example.invalid/dav/item.txt")!, name: "item.txt",
      openedAt: openedAt)
  }

  private func record(
    account: String, id: String = "item-id", folder: Bool = false, encrypted: Bool = false
  ) -> OfflineRecord {
    let item = CloudItem(
      id: id, name: "item.txt", url: URL(string: "https://cloud.example.invalid/dav/item.txt")!,
      isFolder: folder, size: 10, modifiedAt: nil, etag: "\"etag\"",
      isEncryptedBoundary: encrypted)
    return OfflineRecord(accountID: account, item: item, spaceID: "personal")
  }
}
