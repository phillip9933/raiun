import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class OfflineDownloadIdentityTests: XCTestCase {
  private let account = "11111111-1111-4111-8111-111111111111"
  private let space = "personal"

  func testOlderSavedRevisionMatchesTheSameCurrentRemoteIdentity() {
    let saved = record(item: item(etag: "\"old\"", size: 4))
    let current = item(etag: "\"new\"", size: 8)
    XCTAssertEqual(match([saved], [current]), [saved])
  }

  func testFormerURLAndOtherAccountOrSpaceNeverMatch() {
    let current = item()
    let former = record(item: item(url: URL(string: "https://cloud.example.invalid/former.txt")!))
    let foreignAccount = OfflineRecord(accountID: UUID().uuidString, item: current, spaceID: space)
    let foreignSpace = OfflineRecord(accountID: account, item: current, spaceID: "another-space")
    XCTAssertTrue(match([former, foreignAccount, foreignSpace], [current]).isEmpty)
  }

  func testByteDistinctOpaqueIDsAreNotLinguisticAliases() {
    let composed = "caf\u{e9}"
    let decomposed = "cafe\u{301}"
    XCTAssertEqual(composed, decomposed)
    XCTAssertTrue(match([record(item: item(id: composed))], [item(id: decomposed)]).isEmpty)
    let saved = OfflineRecord(accountID: "caf\u{e9}", item: item(), spaceID: space)
    XCTAssertTrue(
      OfflineDownloadIdentity.matching(
        records: [saved], items: [item()], accountID: "cafe\u{301}", spaceID: space
      ).isEmpty)
    let savedSpace = OfflineRecord(accountID: account, item: item(), spaceID: "caf\u{e9}")
    XCTAssertTrue(
      OfflineDownloadIdentity.matching(
        records: [savedSpace], items: [item()], accountID: account, spaceID: "cafe\u{301}"
      ).isEmpty)
  }

  func testByteDifferentURLSpellingsAndSameNameDifferentResourcesNeverMatch() {
    let current = item()
    XCTAssertTrue(match([record(item: item(id: "another"))], [current]).isEmpty)
    let encoded = item(url: URL(string: "https://cloud.example.invalid/%66ile.txt")!)
    XCTAssertTrue(match([record(item: encoded)], [current]).isEmpty)
  }

  func testFoldersAndEncryptedRecordsRemainOutsideLocalSelection() {
    for invalid in [item(folder: true), item(encrypted: true)] {
      XCTAssertTrue(match([record(item: item())], [invalid]).isEmpty)
      XCTAssertTrue(match([record(item: invalid)], [item()]).isEmpty)
    }
  }

  func testCapturedRecordUUIDsAreNotReplacedWhenANewerDownloadAppears() {
    let saved = record(item: item(etag: "\"old\""))
    let captured = match([saved], [item()])
    let replacement = record(item: item())
    let refreshed = match([replacement], [item()])
    XCTAssertEqual(captured, [saved])
    XCTAssertEqual(refreshed, [replacement])
    XCTAssertNotEqual(captured.first?.id, refreshed.first?.id)
  }

  private func match(_ records: [OfflineRecord], _ items: [CloudItem]) -> Set<OfflineRecord> {
    OfflineDownloadIdentity.matching(
      records: records, items: items, accountID: account, spaceID: space)
  }

  private func record(item: CloudItem) -> OfflineRecord {
    OfflineRecord(accountID: account, item: item, spaceID: space)
  }

  private func item(
    id: String = "file", url: URL = URL(string: "https://cloud.example.invalid/file.txt")!,
    etag: String = "\"v1\"", size: Int64 = 4, folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Same display name.txt", url: url, isFolder: folder, size: size,
      modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }
}
