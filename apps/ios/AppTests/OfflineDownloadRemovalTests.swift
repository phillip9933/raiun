#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class OfflineDownloadRemovalTests: XCTestCase {
    private let accountA = "11111111-1111-4111-8111-111111111111"
    private let accountB = "22222222-2222-4222-8222-222222222222"

    func testBatchRemovesOnlyCapturedSelectedAccountCopies() throws {
      let (library, catalog) = try fixture()
      let selected = try save(catalog, account: accountA)
      let retained = try save(catalog, account: accountA)
      let foreign = try save(catalog, account: accountB)
      library.selectAccount(accountA)
      let admission = try library.accessController.captureAdmission()
      let result = library.removeOffline([selected], accountID: accountA, admission: admission)
      XCTAssertEqual(result.removed, 1)
      XCTAssertEqual(result.notRemoved, 0)
      XCTAssertEqual(try catalog.read(accountID: accountA), [retained])
      XCTAssertEqual(try catalog.read(accountID: accountB), [foreign])
    }

    func testStaleRecordCannotRemoveReplacementAndReportsPartialOutcome() throws {
      let (library, catalog) = try fixture()
      let stale = try save(catalog, account: accountA)
      let selected = try save(catalog, account: accountA)
      let replacement = try save(catalog, account: accountA, itemID: stale.item.id)
      library.selectAccount(accountA)
      let result = library.removeOffline(
        [stale, selected], accountID: accountA,
        admission: try library.accessController.captureAdmission())
      XCTAssertEqual(result.removed, 1)
      XCTAssertEqual(result.notRemoved, 1)
      XCTAssertEqual(try catalog.read(accountID: accountA), [replacement])
    }

    func testAccountSwitchMixedAccountsAndRevokedAdmissionAuthorizeNoDeletion() throws {
      let (library, catalog) = try fixture()
      let own = try save(catalog, account: accountA)
      let foreign = try save(catalog, account: accountB)
      library.selectAccount(accountA)
      let admission = try library.accessController.captureAdmission()
      let mixed = library.removeOffline([own, foreign], accountID: accountA, admission: admission)
      XCTAssertEqual(mixed.removed, 0)
      XCTAssertEqual(mixed.notRemoved, 2)
      library.selectAccount(accountB)
      let switched = library.removeOffline([own], accountID: accountA, admission: admission)
      XCTAssertEqual(switched.removed, 0)
      XCTAssertEqual(switched.notRemoved, 1)
      library.selectAccount(accountA)
      library.accessController.lock()
      let revoked = library.removeOffline([own], accountID: accountA, admission: admission)
      XCTAssertEqual(revoked.removed, 0)
      XCTAssertEqual(revoked.notRemoved, 1)
      XCTAssertEqual(try catalog.read(accountID: accountA), [own])
      XCTAssertEqual(try catalog.read(accountID: accountB), [foreign])
    }

    func testClearLocalMatchesOlderSavedRevisionAndRemovesOnlyItsCapturedCopy() throws {
      let (library, catalog) = try fixture()
      let saved = try save(catalog, account: accountA)
      let otherAccount = try save(catalog, account: accountB)
      let current = CloudItem(
        id: saved.item.id, name: saved.item.name, url: saved.item.url,
        isFolder: false, size: 8, modifiedAt: nil, etag: "\"newer-server-version\"")
      library.selectAccount(accountA)
      let captured = OfflineDownloadIdentity.matching(
        records: library.offline, items: [current], accountID: accountA, spaceID: saved.spaceID)
      XCTAssertEqual(captured, [saved])
      let result = library.removeOffline(
        captured, accountID: accountA, admission: try library.accessController.captureAdmission())
      XCTAssertEqual(result.removed, 1)
      XCTAssertEqual(result.notRemoved, 0)
      XCTAssertTrue(try catalog.read(accountID: accountA).isEmpty)
      XCTAssertEqual(try catalog.read(accountID: accountB), [otherAccount])
    }

    private func fixture() throws -> (FileLibrary, OfflineCatalog) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let library = FileLibrary(storageRoot: root)
      library.admit(accountA)
      library.admit(accountB)
      return (library, OfflineCatalog(root: root.appendingPathComponent("Offline")))
    }

    private func save(
      _ catalog: OfflineCatalog, account: String, itemID: String = UUID().uuidString
    ) throws -> OfflineRecord {
      let record = OfflineRecord(
        accountID: account,
        item: CloudItem(
          id: itemID, name: "synthetic.txt",
          url: URL(string: "https://cloud.example.invalid/\(itemID).txt")!, isFolder: false,
          size: 4, modifiedAt: nil, etag: "\"v1\""), spaceID: "personal")
      let pending = try catalog.stagingURL(for: record)
      try Data("data".utf8).write(to: pending)
      _ = try catalog.commit(record, downloadedFile: pending)
      return record
    }
  }
#endif
