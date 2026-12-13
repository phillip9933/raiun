import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class FolderSyncPairTests: XCTestCase {
  typealias Decision = FolderSyncDecision
  typealias Row = FolderSyncPreview.Row
  private let local = Decision.Local(sha256: String(repeating: "a", count: 64))!
  private let remote = Decision.Remote(resourceID: "file", etag: "\"tag\"")!
  private let server = URL(string: "https://sync.example.test")!
  private let root = Data(repeating: 1, count: 32)
  private let folder = Data(repeating: 2, count: 32)
  private let sibling = Data(repeating: 3, count: 32)
  private let child = Data(repeating: 4, count: 32)

  private func account() -> CloudAccount {
    CloudAccount(id: UUID().uuidString, server: server, displayName: "Test")
  }

  private func pair(
    _ owner: CloudAccount, local: [Data]? = nil, name: String = "Folder"
  ) throws -> FolderSyncPair {
    struct Bookmark: Encodable {
      let version = 1
      let accountID: String
      let server: URL
      let bookmark = Data([1])
    }
    let bookmark = try JSONEncoder().encode(Bookmark(accountID: owner.id, server: owner.server))
    let source = try JSONDecoder().decode(FolderBackupSource.self, from: bookmark)
    let space = CloudSpace(
      id: "space", name: "Project", davRoot: server.appendingPathComponent("dav/spaces/space/"),
      rootItemID: "root", isProject: true)
    return FolderSyncPair(
      name: "Device", source: source, space: space,
      folder: space.davRoot.appendingPathComponent(name, isDirectory: true),
      folderID: "folder", lineage: local ?? [root, folder])
  }

  private func fixture() throws -> FolderBackupProfileStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: dir) }
    return FolderBackupProfileStore(library: dir)
  }

  func testSaveKeepsBackupsSeparateAndChecksAccountBindingAndRemoval() async throws {
    let store = try fixture()
    let first = account()
    let other = account()
    let p = try pair(first)
    XCTAssertThrowsError(try store.addSyncPair(p, for: other))
    try store.addSyncPair(p, for: first)
    XCTAssertTrue(try store.read(for: first).profiles.isEmpty)
    XCTAssertNil(try store.syncPairs(for: first).pairs.first?.lastVerifiedCopy)
    XCTAssertTrue(try store.syncPairs(for: other).pairs.isEmpty)
    let different = try pair(other, local: [root, sibling])
    try store.addSyncPair(different, for: other)
    try store.removeAccount(first.id)
    XCTAssertTrue(try store.syncPairs(for: first).pairs.isEmpty)
    XCTAssertEqual(try store.syncPairs(for: other).pairs.map(\.id), [different.id])
  }

  func testFolderReservationsBlockParentsDescendantsAndAccountAliases() async throws {
    let store = try fixture()
    let first = account()
    let second = account()
    let p = try pair(first)
    try store.addSyncPair(p, for: first)
    for lineage in [[root], [root, folder], [root, folder, child]] {
      XCTAssertThrowsError(try store.addSyncPair(pair(second, local: lineage), for: second))
    }
    for cloud in ["folder", "Folder/child", "FOLDER"] {
      XCTAssertThrowsError(
        try store.addSyncPair(pair(first, local: [root, sibling], name: cloud), for: first))
    }
    try store.addSyncPair(pair(first, local: [root, sibling], name: "Folder2"), for: first)
    XCTAssertTrue(p.overlaps(space: p.space, folder: p.space.davRoot))
    XCTAssertFalse(
      p.overlaps(space: p.space, folder: p.space.davRoot.appendingPathComponent("Folder2")))
  }

  func testInterruptedDownloadAndSuccessfulReceiptSurviveReopening() async throws {
    let store = try fixture()
    let owner = account()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let first = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let pending = try store.recordSync(p.id, name: "A", verified: nil, for: owner, revision: first)
    let interrupted = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let phone = FolderSyncReview.Inventory<Decision.Local>(
      entries: [.init(name: "A", value: .file(local))], complete: true)
    let cloud = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [.init(name: "A", value: .file(remote))], complete: true)
    XCTAssertEqual(
      try interrupted.compare(local: phone, remote: cloud).first?.value,
      .conflict(.interruptedDownload))
    let baseline = Decision.Baseline(local: local, remote: remote)
    XCTAssertThrowsError(
      try store.recordSync(p.id, name: "A", verified: baseline, for: owner, revision: first))
    let final = try store.recordSync(
      p.id, name: "A", verified: baseline, for: owner, revision: pending)
    let saved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertNotNil(saved.lastVerifiedCopy)
    XCTAssertEqual(try saved.compare(local: phone, remote: cloud).first?.value, .unchanged)
    XCTAssertEqual(
      try saved.compare(local: phone, remote: .init(entries: [], complete: true)).first?.value,
      .conflict(.previousCopyMissing))
    XCTAssertThrowsError(try store.forgetSyncPair(p.id, for: owner, revision: pending))
    try store.forgetSyncPair(p.id, for: owner, revision: final)
    XCTAssertTrue(try store.syncPairs(for: owner).pairs.isEmpty)
  }

  func testOnlyUnpairedNewFilesAreManualCopyActions() async throws {
    XCTAssertEqual(
      FolderSyncPreview.copy(
        for: Row(name: "A", value: .suggestUpload(source: local, destination: nil))), .upload(local)
    )
    XCTAssertEqual(
      FolderSyncPreview.copy(
        for: Row(name: "A", value: .suggestDownload(source: remote, preserving: nil))),
      .download(remote))
    for name in ["a.iCloud", " file", "a/b", String(repeating: "x", count: 256)] {
      XCTAssertNil(
        FolderSyncPreview.copy(
          for: Row(name: name, value: .suggestDownload(source: remote, preserving: nil))))
    }
    for decision: Decision in [
      .unchanged, .conflict(.noCommonBaseline), .awaitingVerification,
      .suggestUpload(source: local, destination: remote),
      .suggestDownload(source: remote, preserving: local),
    ] {
      XCTAssertNil(FolderSyncPreview.copy(for: Row(name: "A", value: decision)))
    }
    XCTAssertNil(
      FolderSyncPreview.copy(
        for: Row(name: ".hidden", value: .suggestUpload(source: local, destination: nil))))
  }

  func testRestoreRequiresAnAbsentDeviceFileAndUnchangedVerifiedServerCopy() async throws {
    let owner = account()
    var saved = try pair(owner)
    let original = Decision.Baseline(local: local, remote: remote)
    try saved.record(name: "A", verified: original)
    let changed = try XCTUnwrap(Decision.Remote(resourceID: "file", etag: "\"new\""))
    let replaced = try XCTUnwrap(Decision.Remote(resourceID: "other", etag: remote.etag))
    func row(_ version: Decision.Remote, occupied: String? = nil) throws -> Row {
      let entries: [FolderSyncReview.Entry<Decision.Observation<Decision.Local>>] =
        occupied.map { [.init(name: $0, value: .unverified)] } ?? []
      return try XCTUnwrap(
        saved.compare(
          local: .init(entries: entries, complete: true),
          remote: .init(entries: [.init(name: "A", value: .file(version))], complete: true)
        ).first { $0.name == "A" })
    }
    XCTAssertEqual(
      FolderSyncPreview.copy(for: try row(remote)), .restoreDevice(remote, matching: local))
    XCTAssertNil(FolderSyncPreview.copy(for: try row(changed)))
    XCTAssertNil(FolderSyncPreview.copy(for: try row(replaced)))
    XCTAssertNil(FolderSyncPreview.copy(for: try row(remote, occupied: "a")))
    XCTAssertNil(FolderSyncPreview.copy(for: try row(remote, occupied: "A")))
    XCTAssertThrowsError(
      try saved.record(name: "A", verified: .init(local: local, remote: changed)))
    XCTAssertThrowsError(try saved.record(name: "A", verified: nil))
    XCTAssertNoThrow(try saved.record(name: "A", verified: original))
  }

  func testPreviewSingleUseTimeoutRevisionIdentityAndRecomparison() async throws {
    let pair = UUID()
    let revision = UUID()
    let now = ContinuousClock.now
    let row = Row(name: "café", value: .suggestDownload(source: remote, preserving: nil))
    func make(_ rows: [Row]) -> FolderSyncPreview {
      FolderSyncPreview(pairID: pair, revision: revision, rows: rows, now: now)
    }
    let current = make([row])
    XCTAssertThrowsError(try make([row]).consume(row, pairID: UUID(), revision: revision))
    XCTAssertThrowsError(try make([row]).consume(row, pairID: pair, revision: UUID()))
    XCTAssertThrowsError(
      try make([row]).consume(
        row, pairID: pair, revision: revision, now: now.advanced(by: .seconds(180))))
    XCTAssertThrowsError(
      try make([row]).consume(
        Row(name: "cafe\u{301}", value: row.value), pairID: pair, revision: revision))
    XCTAssertThrowsError(try current.confirm(row, against: make([row])))
    XCTAssertEqual(try current.consume(row, pairID: pair, revision: revision), .download(remote))
    XCTAssertThrowsError(try current.consume(row, pairID: pair, revision: revision))
    XCTAssertThrowsError(try current.confirm(row, against: make([])))
    XCTAssertThrowsError(try current.confirm(row, against: make([row])))
    let changed = make([row])
    _ = try changed.consume(row, pairID: pair, revision: revision)
    XCTAssertThrowsError(
      try changed.confirm(row, against: make([Row(name: row.name, value: .unchanged)])))
    let accepted = make([row])
    _ = try accepted.consume(row, pairID: pair, revision: revision)
    XCTAssertNoThrow(try accepted.confirm(row, against: make([row])))
    XCTAssertThrowsError(try accepted.confirm(row, against: make([row])))
  }
}
