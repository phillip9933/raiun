import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class SavedCopySearchTests: XCTestCase {
  func testMatchesCurrentAccountAndCaseInsensitiveNameQueryOnly() {
    let own = record(id: "own", account: "account", name: "Quarterly Plan.pdf")
    let otherAccount = record(id: "other", account: "another", name: "Quarterly Plan.pdf")
    let folder = record(id: "folder", account: "account", name: "Quarterly Plan", folder: true)
    let encrypted = record(
      id: "encrypted", account: "account", name: "Quarterly Plan.vault", encrypted: true)

    let results = SavedCopySearchResults.matching(
      [otherAccount, folder, encrypted, own], accountID: "account", query: "  quarterly plan\n")

    XCTAssertEqual(results.records, [own])
    XCTAssertFalse(results.isCapped)
  }

  func testAccountAndOpaqueRecordIDsUseExactUTF8Identity() {
    let composed = "caf\u{e9}"
    let decomposed = "cafe\u{301}"
    XCTAssertEqual(composed, decomposed)
    let saved = record(id: composed, account: composed, name: "Résumé.pdf")

    XCTAssertTrue(
      SavedCopySearchResults.matching([saved], accountID: decomposed, query: "résumé").records
        .isEmpty)
    XCTAssertNil(
      SavedCopySearchResults.currentRecord(
        saved, in: [saved], accountID: decomposed, query: "résumé"))

    let captured = record(id: composed, account: "account", name: "Résumé.pdf")
    let alias = record(id: decomposed, account: "account", name: "Résumé.pdf")
    XCTAssertNil(
      SavedCopySearchResults.currentRecord(
        captured, in: [alias], accountID: "account", query: "résumé"))
    XCTAssertNil(
      SavedCopySearchResults.currentRecord(
        captured, in: [captured], accountID: "account", query: "  "))
  }

  func testCapsDisplayedResultsAndReportsMoreMatches() {
    let records = (0..<52).map {
      record(id: "file-\($0)", account: "account", name: "Report \($0).txt")
    }

    let results = SavedCopySearchResults.matching(
      records, accountID: "account", query: "report", limit: 50)

    XCTAssertEqual(results.records.count, 50)
    XCTAssertTrue(results.isCapped)
  }

  func testSelectionReturnsFreshCurrentRowAndRejectsStaleOrAmbiguousIdentity() {
    let captured = record(id: "saved-id", account: "account", name: "Report.txt")
    let current = record(
      id: "saved-id", account: "account", name: "Report.txt",
      url: URL(string: "https://cloud.example.invalid/new-location/Report.txt")!)
    XCTAssertNil(
      SavedCopySearchResults.currentRecord(
        captured, in: [current], accountID: "account", query: "report"))
    XCTAssertNil(
      SavedCopySearchResults.currentRecord(
        captured, in: [captured, captured], accountID: "account", query: "report"))
    XCTAssertNil(
      SavedCopySearchResults.currentRecord(
        captured, in: [], accountID: "account", query: "report"))

    XCTAssertEqual(
      SavedCopySearchResults.currentRecord(
        captured, in: [captured], accountID: "account", query: "report"), captured)
  }

  private func record(
    id: String, account: String, name: String, folder: Bool = false,
    encrypted: Bool = false,
    url: URL? = nil
  ) -> OfflineRecord {
    let itemID = "item-\(id)"
    let item = CloudItem(
      id: itemID, name: name,
      url: url ?? URL(string: "https://cloud.example.invalid/\(itemID)")!,
      isFolder: folder, size: 32, modifiedAt: nil, etag: "\"tag\"",
      isEncryptedBoundary: encrypted)
    return OfflineRecord(
      id: id, accountID: account, item: item, spaceID: "personal",
      savedAt: Date(timeIntervalSince1970: 1))
  }
}
