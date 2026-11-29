import Darwin
import Foundation
import XCTest

@testable import RaiunCore

final class RecentFilesStoreTests: XCTestCase {
  private let accountID = "A1111111-1111-4111-8111-111111111111"
  private let server = URL(string: "https://cloud.example.test/base")!
  private let presentedAt = Date(timeIntervalSince1970: 1_700_000_000)
  private var account: CloudAccount {
    CloudAccount(id: accountID, server: server, displayName: "Synthetic")
  }

  func testMRURestartsWithOneHundredMostRecentlyPresentedFiles() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    XCTAssertTrue(try store.read(account: account).isEmpty)
    for number in 0..<105 {
      try store.record(
        account: account, record: record(id: "file-\(number)"),
        presentedAt: presentedAt.addingTimeInterval(Double(number)))
    }
    let restored = try RecentFilesStore(root: root).read(account: account)
    XCTAssertEqual(restored.count, 100)
    XCTAssertEqual(restored.map(\.resourceID), (5..<105).reversed().map { "file-\($0)" })
    XCTAssertEqual(restored.first?.openedAt, presentedAt.addingTimeInterval(104))
    let value = try object(root)
    XCTAssertEqual(Set(value.keys), ["version", "accountID", "server", "entries"])
    let entries = try XCTUnwrap(value["entries"] as? [[String: Any]])
    XCTAssertEqual(
      Set(try XCTUnwrap(entries.first).keys), ["spaceID", "resourceID", "url", "name", "openedAt"])
  }

  func testRepeatPresentationUpdatesMetadataAndUsesCallOrderDespiteClockRollback() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "first"), presentedAt: presentedAt)
    try store.record(account: account, record: record(id: "second"), presentedAt: presentedAt)
    let updated = record(id: "first", name: "renamed.txt", path: "new-name.txt")
    let earlier = presentedAt.addingTimeInterval(-60)
    try store.record(account: account, record: updated, presentedAt: earlier)
    let restored = try store.read(account: account)
    XCTAssertEqual(restored.map(\.resourceID), ["first", "second"])
    XCTAssertEqual(restored.first?.name, "renamed.txt")
    XCTAssertEqual(restored.first?.url, updated.item.url)
    XCTAssertEqual(restored.first?.openedAt, earlier)
  }

  func testOpaqueSpaceAndResourceIdentityAndHashingAreByteExact() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    let spellings = ["caf\u{00e9}", "cafe\u{0301}"]
    for space in spellings {
      for id in spellings {
        try store.record(
          account: account, record: record(id: id, space: space), presentedAt: presentedAt)
      }
    }
    let restored = try RecentFilesStore(root: root).read(account: account)
    XCTAssertEqual(restored.count, 4)
    XCTAssertEqual(Set(restored).count, 4)
    try store.forget(try XCTUnwrap(restored.first), account: account)
    XCTAssertEqual(try store.read(account: account).count, 3)
  }

  func testAccountAndServerBindingsStayExactAcrossRestart() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    let valid = record(id: "file")
    try store.record(account: account, record: valid, presentedAt: presentedAt)
    let original = try Data(contentsOf: index(root))
    for altered in [
      CloudAccount(id: accountID.lowercased(), server: server, displayName: "Alias"),
      CloudAccount(
        id: accountID, server: URL(string: "https://CLOUD.example.test/base")!, displayName: "Alias"
      ),
      CloudAccount(
        id: accountID, server: URL(string: "https://cloud.example.test/other")!,
        displayName: "Other"),
    ] {
      XCTAssertThrowsError(try store.read(account: altered))
      XCTAssertThrowsError(
        try store.record(account: altered, record: valid, presentedAt: presentedAt))
      XCTAssertThrowsError(
        try store.forget(try XCTUnwrap(store.read(account: account).first), account: altered))
    }
    XCTAssertEqual(try Data(contentsOf: index(root)), original)
    let other = CloudAccount(
      id: "B2222222-2222-4222-8222-222222222222", server: server, displayName: "Other")
    XCTAssertTrue(try store.read(account: other).isEmpty)
  }

  func testOrdinaryFileAdmissionRejectsUnsafeMetadataWithoutReplacingHistory() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "good"), presentedAt: presentedAt)
    let original = try Data(contentsOf: index(root))
    for bad in [
      record(id: "folder", folder: true), record(id: "vault", encrypted: true),
      record(id: "negative", size: -1), record(id: "unknown", size: nil),
      record(id: ""), record(id: "newline\n"),
      record(id: "long", name: String(repeating: "a", count: 4_097)),
      record(id: "bad-name", name: "../secret"), record(id: "bad-space", space: ""),
      record(id: String(repeating: "x", count: 4_097)),
      record(id: "long-space", space: String(repeating: "x", count: 4_097)),
      record(
        id: "userinfo",
        absoluteURL: "https://user:private@cloud.example.test/base/dav/spaces/storage/file"),
      record(id: "http", absoluteURL: "http://cloud.example.test/base/dav/spaces/storage/file"),
      record(
        id: "port", absoluteURL: "https://cloud.example.test:444/base/dav/spaces/storage/file"),
      record(
        id: "traversal",
        absoluteURL: "https://cloud.example.test/base/dav/spaces/storage/%252e%252e/file"),
      record(id: "foreign", absoluteURL: "https://other.example.test/base/dav/spaces/storage/file"),
      record(
        id: "query",
        absoluteURL: "https://cloud.example.test/base/dav/spaces/storage/file?token=private"),
      record(
        id: "alias", absoluteURL: "https://cloud.example.test/base/dav/spaces/storage/a%252fb"),
      record(id: "vault-path", path: "nested.vault/file"),
      record(id: "root", absoluteURL: "https://cloud.example.test/base/dav/spaces/storage"),
      record(
        id: "directory", absoluteURL: "https://cloud.example.test/base/dav/spaces/storage/file/"),
      record(id: "wrong-base", absoluteURL: "https://cloud.example.test/dav/spaces/storage/file"),
    ] {
      XCTAssertThrowsError(
        try RecentFilesStore.validatePresentationMetadata(account: account, record: bad))
      XCTAssertThrowsError(
        try store.record(account: account, record: bad, presentedAt: presentedAt))
      XCTAssertEqual(try Data(contentsOf: index(root)), original)
    }
    for date in [Date(timeIntervalSince1970: -1), Date(timeIntervalSince1970: .infinity)] {
      XCTAssertThrowsError(
        try store.record(account: account, record: record(id: "date"), presentedAt: date))
    }
    XCTAssertEqual(try Data(contentsOf: index(root)), original)
  }

  func testServerPathOwnershipDoesNotMergeUnicodeSpellings() throws {
    let root = try workspace()
    let composed = URL(string: "https://cloud.example.test/caf%C3%A9")!
    let owner = CloudAccount(id: accountID, server: composed, displayName: "Synthetic")
    let wrongPath = record(
      id: "wrong", absoluteURL: "https://cloud.example.test/cafe%CC%81/dav/spaces/storage/file")
    XCTAssertThrowsError(
      try RecentFilesStore(root: root).record(
        account: owner, record: wrongPath, presentedAt: presentedAt))
  }

  func testForgetPersistsOnlyHistoryAndCannotDeleteAnyOfflineFile() throws {
    let root = try workspace()
    let source = root.appendingPathComponent("private-offline-file")
    try Data("synthetic document".utf8).write(to: source)
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "first"), presentedAt: presentedAt)
    try store.record(account: account, record: record(id: "second"), presentedAt: presentedAt)
    let first = try XCTUnwrap(store.read(account: account).last)
    try store.forget(first, account: account)
    try store.forget(first, account: account)
    XCTAssertEqual(
      try RecentFilesStore(root: root).read(account: account).map(\.resourceID), ["second"])
    XCTAssertEqual(try Data(contentsOf: source), Data("synthetic document".utf8))
  }

  func testCorruptVersionDuplicateIdentityBindingAndPathFailClosed() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "file"), presentedAt: presentedAt)
    let original = try object(root)
    let entry = try XCTUnwrap((original["entries"] as? [[String: Any]])?.first)
    var wrongEntry = entry
    wrongEntry["url"] = "https://foreign.example.test/dav/spaces/storage/file"
    var negativeTime = entry
    negativeTime["openedAt"] = Date(timeIntervalSince1970: -1).timeIntervalSinceReferenceDate
    for (key, replacement) in [
      ("version", 2 as Any), ("accountID", accountID.lowercased()),
      ("server", "https://foreign.example.test"), ("entries", [entry, entry]),
      ("entries", Array(repeating: entry, count: 101)),
      ("entries", [wrongEntry]), ("entries", [negativeTime]),
    ] {
      var corrupted = original
      corrupted[key] = replacement
      try overwrite(corrupted, root: root)
      XCTAssertThrowsError(try store.read(account: account))
      let before = try Data(contentsOf: index(root))
      XCTAssertThrowsError(
        try store.record(account: account, record: record(id: "new"), presentedAt: presentedAt))
      XCTAssertEqual(try Data(contentsOf: index(root)), before)
    }
    try Data("{broken".utf8).write(to: index(root))
    XCTAssertThrowsError(try store.read(account: account))
  }

  func testOversizedSparsePayloadIsRejectedBeforeReading() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    _ = try store.read(account: account)
    let descriptor = Darwin.open(index(root).path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    guard descriptor >= 0 else { return }
    defer { Darwin.close(descriptor) }
    XCTAssertEqual(Darwin.ftruncate(descriptor, off_t(RecentFilesDisk.maximumBytes + 1)), 0)
    XCTAssertThrowsError(try store.read(account: account)) {
      XCTAssertEqual($0 as? RecentFilesStoreError, .sizeLimit)
    }
  }

  func testPrivateModesBackupExclusionAndInterruptedPendingRecovery() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "committed"), presentedAt: presentedAt)
    let pending = directory(root).appendingPathComponent("recents.json.pending")
    XCTAssertTrue(
      FileManager.default.createFile(
        atPath: pending.path, contents: Data("interrupted".utf8),
        attributes: [.posixPermissions: 0o600]))
    XCTAssertEqual(
      try RecentFilesStore(root: root).read(account: account).map(\.resourceID), ["committed"])
    XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
    XCTAssertEqual(
      (try FileManager.default.attributesOfItem(atPath: index(root).path)[.posixPermissions]
        as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual(
      (try FileManager.default.attributesOfItem(atPath: directory(root).path)[.posixPermissions]
        as? NSNumber)?.intValue, 0o700)
    XCTAssertEqual(
      try directory(root).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
      true)
    XCTAssertEqual(
      try root.appendingPathComponent("Recents").resourceValues(forKeys: [.isExcludedFromBackupKey])
        .isExcludedFromBackup, true)
  }

  func testUnsafePayloadLeavesNeverFollowOrDeleteExternalFiles() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    _ = try store.read(account: account)
    let external = root.appendingPathComponent("untouched")
    let bytes = Data("not a cache".utf8)
    XCTAssertTrue(
      FileManager.default.createFile(
        atPath: external.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
    for kind in 0..<3 {
      if kind == 0 { XCTAssertEqual(Darwin.symlink(external.path, index(root).path), 0) }
      if kind == 1 { XCTAssertEqual(Darwin.link(external.path, index(root).path), 0) }
      if kind == 2 { XCTAssertEqual(Darwin.mkfifo(index(root).path, mode_t(0o600)), 0) }
      XCTAssertThrowsError(try store.read(account: account))
      XCTAssertThrowsError(try store.removeAccount(accountID: accountID))
      XCTAssertEqual(try Data(contentsOf: external), bytes)
      try FileManager.default.removeItem(at: index(root))
      // The durable removal marker remains; only the synthetic obstruction is replaced.
      try FileManager.default.removeItem(at: directory(root).appendingPathComponent("removed"))
    }
  }

  func testPendingAndAccountSymlinksPreserveHistoryAndOutsideDirectory() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "committed"), presentedAt: presentedAt)
    let original = try Data(contentsOf: index(root))
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    let pending = directory(root).appendingPathComponent("recents.json.pending")
    XCTAssertEqual(Darwin.symlink(outside.path, pending.path), 0)
    XCTAssertThrowsError(
      try store.record(account: account, record: record(id: "new"), presentedAt: presentedAt))
    XCTAssertEqual(try Data(contentsOf: index(root)), original)
    try FileManager.default.removeItem(at: pending)
    let moved = root.appendingPathComponent("saved-account")
    try FileManager.default.moveItem(at: directory(root), to: moved)
    XCTAssertEqual(Darwin.symlink(outside.path, directory(root).path), 0)
    XCTAssertThrowsError(try store.read(account: account))
    XCTAssertThrowsError(try store.removeAccount(accountID: accountID))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  func testRootAndRecentsDirectoryAliasesCannotAuthorizeWrites() throws {
    let root = try workspace()
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    let alias = root.appendingPathComponent("Library-alias", isDirectory: true)
    XCTAssertEqual(Darwin.symlink(outside.path, alias.path), 0)
    let aliasedStore = try RecentFilesStore(root: alias)
    XCTAssertThrowsError(try aliasedStore.read(account: account))
    XCTAssertThrowsError(try aliasedStore.removeAccount(accountID: accountID))
    XCTAssertEqual(Darwin.symlink(outside.path, root.appendingPathComponent("Recents").path), 0)
    let store = try RecentFilesStore(root: root)
    XCTAssertThrowsError(
      try store.record(account: account, record: record(id: "file"), presentedAt: presentedAt))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  func testPermanentRemovalSurvivesRestartRejectsLateWritesAndIsAccountScoped() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    try store.record(account: account, record: record(id: "file"), presentedAt: presentedAt)
    let old = try XCTUnwrap(store.read(account: account).first)
    // The app's durable removal journal intent must precede this boundary.
    try store.removeAccount(accountID: accountID)
    try RecentFilesStore(root: root).removeAccount(accountID: accountID)
    XCTAssertTrue(try store.read(account: account).isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: index(root).path))
    XCTAssertThrowsError(
      try store.record(account: account, record: record(id: "late"), presentedAt: presentedAt)
    ) {
      XCTAssertEqual($0 as? RecentFilesStoreError, .accountRemoved)
    }
    XCTAssertThrowsError(try store.forget(old, account: account)) {
      XCTAssertEqual($0 as? RecentFilesStoreError, .accountRemoved)
    }
    let fresh = CloudAccount(id: UUID().uuidString, server: server, displayName: "Fresh sign-in")
    let freshRecord = OfflineRecord(
      accountID: fresh.id, item: record(id: "new").item, spaceID: "drive")
    try store.record(account: fresh, record: freshRecord, presentedAt: presentedAt)
    XCTAssertEqual(try store.read(account: fresh).count, 1)
  }

  func testFailedRemovalRetainsIntentAndRetriesFixedPayloadWithoutDecoding() throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    _ = try store.read(account: account)
    try FileManager.default.createDirectory(at: index(root), withIntermediateDirectories: false)
    XCTAssertThrowsError(try store.removeAccount(accountID: accountID))
    let marker = directory(root).appendingPathComponent("removed")
    XCTAssertEqual(try Data(contentsOf: marker).count, 0)
    XCTAssertThrowsError(
      try store.record(account: account, record: record(id: "late"), presentedAt: presentedAt)
    ) {
      XCTAssertEqual($0 as? RecentFilesStoreError, .accountRemoved)
    }
    try FileManager.default.removeItem(at: index(root))
    XCTAssertTrue(
      FileManager.default.createFile(
        atPath: index(root).path, contents: Data("corrupt".utf8),
        attributes: [.posixPermissions: 0o600]))
    try RecentFilesStore(root: root).removeAccount(accountID: accountID)
    XCTAssertTrue(try store.read(account: account).isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: index(root).path))
  }

  func testMetadataPreflightNeedsNoLocalFileAndRejectsMalformedAccountIdentity() throws {
    let owner = account
    let metadata = record(id: "no-local-file")
    XCTAssertNoThrow(
      try RecentFilesStore.validatePresentationMetadata(account: owner, record: metadata))
    let invalidOwner = CloudAccount(
      id: "not-an-account-UUID", server: server, displayName: "Invalid")
    let invalidAccountRecord = OfflineRecord(
      accountID: invalidOwner.id, item: metadata.item, spaceID: metadata.spaceID)
    XCTAssertThrowsError(
      try RecentFilesStore.validatePresentationMetadata(
        account: invalidOwner, record: invalidAccountRecord))
    let mismatched = OfflineRecord(
      accountID: UUID().uuidString, item: metadata.item, spaceID: metadata.spaceID)
    XCTAssertThrowsError(
      try RecentFilesStore.validatePresentationMetadata(account: owner, record: mismatched))
  }

  func testAlreadyCancelledPresentationCannotReplacePriorHistory() async throws {
    let root = try workspace()
    let store = try RecentFilesStore(root: root)
    let owner = account
    let date = presentedAt
    let next = record(id: "cancelled")
    try store.record(account: owner, record: record(id: "committed"), presentedAt: date)
    let original = try Data(contentsOf: index(root))
    let operation = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try store.record(account: owner, record: next, presentedAt: date)
    }
    do {
      try await operation.value
      XCTFail("A cancelled presentation must not be recorded")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertEqual(try Data(contentsOf: index(root)), original)
    XCTAssertEqual(try store.read(account: owner).map(\.resourceID), ["committed"])
  }

  private func record(
    id: String, space: String = "graph-drive", name: String = "document.txt", path: String? = nil,
    absoluteURL: String? = nil, folder: Bool = false, encrypted: Bool = false, size: Int64? = 10
  ) -> OfflineRecord {
    let url =
      absoluteURL.flatMap(URL.init(string:))
      ?? server.appendingPathComponent("dav/spaces/storage").appendingPathComponent(path ?? id)
    return OfflineRecord(
      accountID: accountID,
      item: CloudItem(
        id: id, name: name, url: url, isFolder: folder, size: size, modifiedAt: nil,
        etag: nil, isEncryptedBoundary: encrypted), spaceID: space)
  }

  private func workspace() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "recents-\(UUID().uuidString)", isDirectory: true
    ).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
  private func directory(_ root: URL) -> URL {
    root.appendingPathComponent("Recents").appendingPathComponent(accountID.lowercased())
  }
  private func index(_ root: URL) -> URL { directory(root).appendingPathComponent("recents.json") }
  private func object(_ root: URL) throws -> [String: Any] {
    try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: index(root))) as? [String: Any])
  }
  private func overwrite(_ value: [String: Any], root: URL) throws {
    try JSONSerialization.data(withJSONObject: value).write(to: index(root))
  }
}
