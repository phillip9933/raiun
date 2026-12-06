import Darwin
import Foundation
import XCTest

@testable import RaiunCore

final class FavoriteInventoryStoreTests: XCTestCase {
  private let accountID = "A1111111-1111-4111-8111-111111111111"
  private let otherID = "B2222222-2222-4222-8222-222222222222"
  private let server = URL(string: "https://cloud.example.test")!
  private var account: CloudAccount {
    CloudAccount(id: accountID, server: server, displayName: "Synthetic")
  }
  private var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/storage"),
      rootItemID: "root")
  }
  private let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)

  func testVerifiedSnapshotRestartsAsExplicitlyCachedKindFreeLocators() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    let verified = try snapshot()
    try store.write(verified, for: account, fetchedAt: fetchedAt)
    let cached = try XCTUnwrap(FavoriteInventoryStore(root: root).read(account: account))
    XCTAssertEqual(cached.accountID, accountID)
    XCTAssertEqual(cached.server, server)
    XCTAssertEqual(cached.fetchedAt, fetchedAt)
    XCTAssertEqual(cached.spaces, [space])
    XCTAssertEqual(cached.locators, verified.locators)
    let archive = try object(root)
    XCTAssertEqual((archive["spaces"] as? [Any])?.count, 1)
    let entries = try XCTUnwrap(archive["locators"] as? [[String: Any]])
    XCTAssertEqual(Set(try XCTUnwrap(entries.first).keys), ["spaceID", "resourceID", "url"])
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: directory(root).appendingPathComponent("inventory.json.pending").path))
    let attributes = try FileManager.default.attributesOfItem(atPath: index(root).path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 1)
    let favoriteRoot = root.appendingPathComponent("Favorites")
    XCTAssertEqual(
      try favoriteRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
      true)
    XCTAssertEqual(
      (try FileManager.default.attributesOfItem(atPath: directory(root).path)[.posixPermissions]
        as? NSNumber)?.intValue, 0o700)
  }

  func testDistinctCanonicalUnicodeIDsAndPathsStayByteExactAcrossRestart() throws {
    let root = try workspace()
    let ids = ["caf\u{00e9}", "cafe\u{0301}"]
    let store = try FavoriteInventoryStore(root: root)
    try store.write(snapshot(ids: ids), for: account, fetchedAt: fetchedAt)
    let cached = try XCTUnwrap(FavoriteInventoryStore(root: root).read(account: account))
    XCTAssertEqual(cached.locators.count, 2)
    XCTAssertEqual(cached.locators.map { Data($0.resourceID.utf8) }, ids.map { Data($0.utf8) })
    XCTAssertNotEqual(
      Data(cached.locators[0].url.path.utf8), Data(cached.locators[1].url.path.utf8))
  }

  func testEmptyVerifiedInventoryRemainsAnExplicitCachedValue() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    XCTAssertNil(try store.read(account: account))
    try store.write(snapshot(ids: []), for: account, fetchedAt: fetchedAt)
    let cached = try XCTUnwrap(store.read(account: account))
    XCTAssertTrue(cached.locators.isEmpty)
    XCTAssertEqual(cached.fetchedAt, fetchedAt)
    XCTAssertEqual(cached.spaces, [space])
  }

  func testRejectedReplacementPreservesPriorCacheAndTimestamp() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    let valid = try snapshot()
    try store.write(valid, for: account, fetchedAt: fetchedAt)
    let original = try Data(contentsOf: index(root))
    let duplicate = FavoriteSnapshot(
      accountID: accountID, server: server, spaces: [space],
      locators: valid.locators + valid.locators)
    for candidate in [
      duplicate,
      FavoriteSnapshot(
        accountID: accountID, server: server, spaces: [space],
        locators: Array(repeating: valid.locators[0], count: 100_001)),
    ] {
      XCTAssertThrowsError(
        try store.write(candidate, for: account, fetchedAt: fetchedAt.addingTimeInterval(60)))
      XCTAssertEqual(try Data(contentsOf: index(root)), original)
    }
    for date in [Date(timeIntervalSince1970: -1), Date(timeIntervalSince1970: .infinity)] {
      XCTAssertThrowsError(try store.write(valid, for: account, fetchedAt: date))
      XCTAssertEqual(try Data(contentsOf: index(root)), original)
    }
    XCTAssertEqual(try store.read(account: account)?.fetchedAt, fetchedAt)
  }

  func testExactAccountAndServerBindingRejectsMismatchedReadOrWrite() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    let valid = try snapshot()
    try store.write(valid, for: account, fetchedAt: fetchedAt)
    let foreign = CloudAccount(
      id: accountID, server: URL(string: "https://other.example.test")!, displayName: "Other")
    XCTAssertThrowsError(try store.read(account: foreign))
    XCTAssertThrowsError(try store.write(valid, for: foreign))
    let wrongAccount = FavoriteSnapshot(
      accountID: otherID, server: server, spaces: [space], locators: valid.locators)
    XCTAssertThrowsError(try store.write(wrongAccount, for: account))
    let wrongLocator = FavoriteLocator(
      accountID: otherID, space: space, resourceID: "first",
      url: space.davRoot.appendingPathComponent("first"))
    XCTAssertThrowsError(
      try store.write(
        FavoriteSnapshot(
          accountID: accountID, server: server, spaces: [space], locators: [wrongLocator]),
        for: account))
    XCTAssertEqual(try store.read(account: account)?.locators, valid.locators)
    XCTAssertNil(
      try store.read(account: CloudAccount(id: otherID, server: server, displayName: "Other")))
  }

  func testCorruptVersionBindingAndLocatorGeometryNeverBecomeCachedResults() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    try store.write(snapshot(), for: account, fetchedAt: fetchedAt)
    let original = try object(root)
    var cases: [[String: Any]] = []
    var changed = original
    changed["version"] = 2
    cases.append(changed)
    changed = original
    changed["accountID"] = otherID
    cases.append(changed)
    changed = original
    changed["server"] = "https://other.example.test"
    cases.append(changed)
    var entries = try XCTUnwrap(original["locators"] as? [[String: Any]])
    for (key, value) in [
      ("spaceID", "missing"), ("resourceID", "  "),
      ("url", "https://other.example.test/dav/spaces/storage/first"),
      ("url", "https://cloud.example.test/dav/spaces/storage-other/first"),
      ("url", "https://cloud.example.test/dav/spaces/storage/Secret.vault/first"),
      ("url", "https://cloud.example.test/dav/spaces/storage/%252fsecret"),
      ("url", space.davRoot.absoluteString),
    ] {
      changed = original
      var row = entries[0]
      row[key] = value
      changed["locators"] = [row]
      cases.append(changed)
    }
    changed = original
    entries.append(entries[0])
    changed["locators"] = entries
    cases.append(changed)
    for value in cases {
      try JSONSerialization.data(withJSONObject: value).write(to: index(root))
      XCTAssertThrowsError(try store.read(account: account))
    }
    try Data("invalid JSON".utf8).write(to: index(root))
    XCTAssertThrowsError(try store.read(account: account))
    // A new verified response can repair malformed payload data, not a tombstone.
    try store.write(snapshot(ids: ["updated"]), for: account, fetchedAt: fetchedAt)
    XCTAssertEqual(try store.read(account: account)?.locators.first?.resourceID, "updated")
  }

  func testOversizedSparsePayloadIsRejectedBeforeReadingItsBytes() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    try store.write(snapshot(), for: account, fetchedAt: fetchedAt)
    let file = Darwin.open(index(root).path, O_WRONLY | O_NOFOLLOW)
    XCTAssertGreaterThanOrEqual(file, 0)
    defer { Darwin.close(file) }
    XCTAssertEqual(Darwin.ftruncate(file, off_t(FavoriteInventoryStore.maximumBytes + 1)), 0)
    XCTAssertThrowsError(try store.read(account: account)) {
      XCTAssertEqual($0 as? FavoriteInventoryStoreError, .sizeLimit)
    }
  }

  func testInterruptedPendingPayloadIsDiscardedWithoutReplacingPriorCache() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    try store.write(snapshot(), for: account, fetchedAt: fetchedAt)
    let pending = directory(root).appendingPathComponent("inventory.json.pending")
    try Data("interrupted partial replacement".utf8).write(to: pending)
    XCTAssertEqual(Darwin.chmod(pending.path, 0o600), 0)
    let reopened = try FavoriteInventoryStore(root: root)
    XCTAssertEqual(try reopened.read(account: account)?.locators.first?.resourceID, "first")
    XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
  }

  func testSymlinkHardlinkAndFifoPayloadsAreRefusedWithoutTouchingOriginal() throws {
    for kind in 0...2 {
      let root = try workspace()
      let store = try FavoriteInventoryStore(root: root)
      try store.write(snapshot(), for: account, fetchedAt: fetchedAt)
      let original = root.appendingPathComponent("unrelated")
      try FileManager.default.moveItem(at: index(root), to: original)
      if kind == 0 {
        try FileManager.default.createSymbolicLink(at: index(root), withDestinationURL: original)
      }
      if kind == 1 { try FileManager.default.linkItem(at: original, to: index(root)) }
      if kind == 2 { XCTAssertEqual(Darwin.mkfifo(index(root).path, 0o600), 0) }
      let bytes = try Data(contentsOf: original)
      XCTAssertThrowsError(try store.read(account: account))
      XCTAssertThrowsError(try store.write(snapshot(), for: account))
      XCTAssertEqual(try Data(contentsOf: original), bytes)
    }
  }

  func testRootAccountAndPendingSymlinksNeverAuthorizeOutsideWrites() throws {
    for component in ["Favorites", accountID.lowercased(), "inventory.json.pending"] {
      let root = try workspace()
      let store = try FavoriteInventoryStore(root: root)
      try store.write(snapshot(), for: account, fetchedAt: fetchedAt)
      let target =
        component == "Favorites"
        ? root.appendingPathComponent("Favorites")
        : component == accountID.lowercased()
          ? directory(root) : directory(root).appendingPathComponent(component)
      let outside = root.appendingPathComponent("preserved-outside", isDirectory: true)
      if component == "inventory.json.pending" {
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
      } else {
        try FileManager.default.moveItem(at: target, to: outside)
      }
      try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
      XCTAssertThrowsError(try store.write(snapshot(), for: account))
      XCTAssertThrowsError(try store.read(account: account))
      if component == "inventory.json.pending" {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
      }
    }
  }

  func testRemovalTombstoneSurvivesRestartAndRejectsEveryLateWrite() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    let old = try snapshot()
    try store.write(old, for: account, fetchedAt: fetchedAt)
    // Removal must not decode the old inventory.
    try Data("corrupt old cache".utf8).write(to: index(root))
    try store.removeAccount(accountID: accountID)
    XCTAssertFalse(FileManager.default.fileExists(atPath: index(root).path))
    let marker = directory(root).appendingPathComponent("removed")
    XCTAssertEqual(try Data(contentsOf: marker).count, 0)
    let reopened = try FavoriteInventoryStore(root: root)
    XCTAssertNil(try reopened.read(account: account))
    XCTAssertNoThrow(try reopened.removeAccount(accountID: accountID))
    XCTAssertThrowsError(try reopened.write(old, for: account)) {
      XCTAssertEqual($0 as? FavoriteInventoryStoreError, .accountRemoved)
    }
    let newServer = CloudAccount(
      id: accountID, server: URL(string: "https://new.example.test")!, displayName: "New")
    XCTAssertThrowsError(
      try reopened.write(
        FavoriteSnapshot(accountID: accountID, server: newServer.server, spaces: [], locators: []),
        for: newServer))
  }

  func testFailedRemovalKeepsDurableIntentAndRetryFinishesOnlyOwnedPayloads() throws {
    let root = try workspace()
    let store = try FavoriteInventoryStore(root: root)
    let old = try snapshot()
    try store.write(old, for: account, fetchedAt: fetchedAt)
    try FileManager.default.removeItem(at: index(root))
    try FileManager.default.createDirectory(at: index(root), withIntermediateDirectories: false)
    XCTAssertThrowsError(try store.removeAccount(accountID: accountID))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: directory(root).appendingPathComponent("removed").path)
    )
    XCTAssertThrowsError(try store.write(old, for: account)) {
      XCTAssertEqual($0 as? FavoriteInventoryStoreError, .accountRemoved)
    }
    try FileManager.default.removeItem(at: index(root))
    XCTAssertNoThrow(try FavoriteInventoryStore(root: root).removeAccount(accountID: accountID))
    XCTAssertNil(try store.read(account: account))
  }

  private func workspace() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "favorite-cache-\(UUID().uuidString)", isDirectory: true
    ).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }

  private func directory(_ root: URL) -> URL {
    root.appendingPathComponent("Favorites").appendingPathComponent(accountID.lowercased())
  }
  private func index(_ root: URL) -> URL {
    directory(root).appendingPathComponent("inventory.json")
  }
  private func object(_ root: URL) throws -> [String: Any] {
    try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: index(root))) as? [String: Any])
  }

  private func snapshot(ids: [String] = ["first"]) throws -> FavoriteSnapshot {
    let rows = ids.map { id in
      "<d:response><d:href>/dav/spaces/storage/\(id)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
    }.joined()
    let body = Data(
      "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">\(rows)</d:multistatus>"
        .utf8)
    return try FavoriteInventoryParser.parse(
      HTTPResponse(
        status: 207, body: body, contentRange: ids.isEmpty ? nil : "0-\(ids.count - 1)/\(ids.count)"
      ),
      account: account, spaces: [space],
      endpoint: server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true))
  }
}
