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
  private let rootIdentity = Data(repeating: 5, count: 32)
  private let folderIdentity = Data(repeating: 6, count: 32)
  private let siblingIdentity = Data(repeating: 7, count: 32)
  private let childIdentity = Data(repeating: 8, count: 32)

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
      folderID: "folder", lineage: local ?? [folderIdentity, root, folder])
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
    let different = try pair(other, local: [siblingIdentity, root, sibling])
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
    for lineage in [
      [rootIdentity, root],
      [siblingIdentity, root, folder],  // Same path after the directory identity changed.
      [childIdentity, root, folder, child],
      [folderIdentity, root, sibling],  // Same directory through an alternate path.
    ] {
      XCTAssertThrowsError(try store.addSyncPair(pair(second, local: lineage), for: second)) {
        XCTAssertEqual($0 as? FolderSyncPreview.Failure, .overlap)
      }
    }
    for cloud in ["folder", "Folder/child", "FOLDER"] {
      XCTAssertThrowsError(
        try store.addSyncPair(
          pair(first, local: [siblingIdentity, root, sibling], name: cloud), for: first))
    }
    try store.addSyncPair(
      pair(first, local: [siblingIdentity, root, sibling], name: "Folder2"), for: first)
    XCTAssertTrue(p.overlaps(space: p.space, folder: p.space.davRoot))
    XCTAssertFalse(
      p.overlaps(space: p.space, folder: p.space.davRoot.appendingPathComponent("Folder2")))
  }

  func testUnusableLineageCannotClearAReservation() async throws {
    let store = try fixture()
    let owner = account()
    let valid = [folderIdentity, root, folder]
    for lineage in [[], [root], [Data([1]), root], [folderIdentity, Data([1])], [root, root]] {
      XCTAssertTrue(FolderSyncPair.overlaps(lineage, valid))
      XCTAssertTrue(FolderSyncPair.overlaps(valid, lineage))
      XCTAssertThrowsError(try store.requireFreeLocalFolder(lineage, account: owner)) {
        XCTAssertEqual($0 as? FolderSyncPreview.Failure, .overlap)
      }
    }
  }

  func testSeparateServerReceiptRecognizesOnlyTheExactSavedVersion() async throws {
    let store = try fixture()
    let owner = account()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let name = "plan.txt"
    let other = try XCTUnwrap(Decision.Local(sha256: String(repeating: "c", count: 64)))
    let version = Decision.Baseline(local: other, remote: remote)
    let saved = try store.recordServerCopy(
      p.id, name: name, verified: version, for: owner, revision: revision)
    let reopened = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let copy = try XCTUnwrap(FolderSyncReview.serverCopyName(for: name, remote: remote))
    func decision(
      _ original: Decision.Local?, sibling: Decision.Local?, current: Decision.Remote?
    ) throws -> Decision {
      var entries: [FolderSyncReview.Entry<Decision.Observation<Decision.Local>>] = []
      if let original { entries.append(.init(name: name, value: .file(original))) }
      if let sibling { entries.append(.init(name: copy, value: .file(sibling))) }
      let rows = try reopened.compare(
        local: .init(entries: entries, complete: true),
        remote: .init(
          entries: current.map { [.init(name: name, value: .file($0))] } ?? [], complete: true))
      XCTAssertEqual(rows.map(\.name), [name])
      return try XCTUnwrap(rows.first?.value)
    }
    XCTAssertEqual(try decision(local, sibling: other, current: remote), .serverCopySaved)
    XCTAssertEqual(
      try decision(local, sibling: local, current: remote), .conflict(.noCommonBaseline))
    XCTAssertEqual(try decision(other, sibling: nil, current: remote), .unchanged)
    XCTAssertEqual(
      try decision(nil, sibling: other, current: remote), .conflict(.previousCopyMissing))
    XCTAssertEqual(
      try decision(local, sibling: other, current: nil), .conflict(.previousCopyMissing))
    let replacement = try XCTUnwrap(Decision.Remote(resourceID: "new", etag: remote.etag))
    XCTAssertEqual(
      try decision(other, sibling: nil, current: replacement), .conflict(.remoteIdentityChanged))
    guard case .offerServerCopy(let repeatCopy) = try decision(local, sibling: nil, current: remote)
    else { return XCTFail("Missing sibling should require a new reviewed copy") }
    XCTAssertEqual(repeatCopy.previousDownload, other)
    XCTAssertThrowsError(
      try store.recordServerCopy(
        p.id, name: name, verified: version, for: owner, revision: revision))
    XCTAssertThrowsError(
      try store.recordServerCopy(
        p.id, name: name, verified: .init(local: local, remote: remote), for: owner, revision: saved
      ))
    XCTAssertEqual(try store.syncPairs(for: owner).revision, saved)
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

  func testLocalEditCanAdvanceOnlyTheReviewedReceiptAndSameServerIdentity() async throws {
    let owner = account()
    let store = try fixture()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let previous = Decision.Baseline(local: local, remote: remote)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let revision = try store.recordSync(
      p.id, name: "A.txt", verified: previous, for: owner, revision: initial)
    let edited = try XCTUnwrap(Decision.Local(sha256: String(repeating: "c", count: 64)))
    let current = try XCTUnwrap(Decision.Remote(resourceID: "file", etag: "\"next\""))
    let replaced = try XCTUnwrap(Decision.Remote(resourceID: "different", etag: "\"next\""))
    let updated = Decision.Baseline(local: edited, remote: current)
    func save(
      _ version: Decision.Baseline, previous old: Decision.Baseline,
      name: String = "A.txt", token: UUID
    ) throws -> UUID {
      try store.recordLocalEdit(
        p.id, name: name, previous: old, verified: version, for: owner, revision: token)
    }
    XCTAssertThrowsError(try save(updated, previous: previous, token: initial))
    XCTAssertThrowsError(try save(updated, previous: previous, name: "a.txt", token: revision))
    XCTAssertThrowsError(try save(updated, previous: updated, token: revision))
    XCTAssertThrowsError(
      try save(.init(local: edited, remote: replaced), previous: previous, token: revision))
    XCTAssertThrowsError(
      try save(.init(local: edited, remote: remote), previous: previous, token: revision))
    XCTAssertThrowsError(
      try save(.init(local: local, remote: current), previous: previous, token: revision))
    let pair = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let device = FolderSyncReview.Inventory<Decision.Local>(
      entries: [.init(name: "A.txt", value: .file(edited))], complete: true)
    let cloud = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [.init(name: "A.txt", value: .file(remote))], complete: true)
    XCTAssertNil(
      FolderSyncPreview.copy(for: try XCTUnwrap(pair.compare(local: device, remote: cloud).first)))
    let offer = try XCTUnwrap(
      pair.compare(local: device, remote: cloud, offerLocalEdits: true).first)
    XCTAssertEqual(
      FolderSyncPreview.copy(for: offer), .uploadEdit(local: edited, previous: previous))
    let saved = try save(updated, previous: previous, token: revision)
    XCTAssertThrowsError(try save(updated, previous: previous, token: saved))
    let reopened = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertEqual(
      try reopened.compare(
        local: device,
        remote: .init(entries: [.init(name: "A.txt", value: .file(current))], complete: true)
      ).first?.value, .unchanged)
  }

  func testCloudRestoreRequiresPositiveAbsenceOriginalBytesAndPreviousReceipt() async throws {
    let owner = account()
    let store = try fixture()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let original = Decision.Baseline(local: local, remote: remote)
    let first = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let revision = try store.recordSync(
      p.id, name: "A", verified: original, for: owner, revision: first)
    let saved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let changed = try XCTUnwrap(Decision.Local(sha256: String(repeating: "b", count: 64)))
    func action(
      _ file: Decision.Local, occupied: String? = nil, complete: Bool = true
    ) throws -> FolderSyncPreview.Copy? {
      let cloud: [FolderSyncReview.Entry<Decision.Observation<Decision.Remote>>] =
        occupied.map { [.init(name: $0, value: .unverified)] } ?? []
      let rows = try saved.compare(
        local: .init(entries: [.init(name: "A", value: .file(file))], complete: true),
        remote: .init(entries: cloud, complete: complete), offerCloudRestore: true)
      return FolderSyncPreview.copy(for: try XCTUnwrap(rows.first { $0.name == "A" }))
    }
    XCTAssertEqual(try action(local), .restoreCloud(local, previous: remote))
    XCTAssertNil(try action(changed))
    XCTAssertNil(try action(local, occupied: "a"))
    XCTAssertNil(try action(local, occupied: "A"))
    XCTAssertThrowsError(try action(local, complete: false))
    let created = try XCTUnwrap(Decision.Remote(resourceID: "new", etag: "\"created\""))
    XCTAssertThrowsError(
      try store.recordCloudRestore(
        p.id, name: "A", previous: original, created: created, for: owner, revision: first))
    XCTAssertThrowsError(
      try store.recordCloudRestore(
        p.id, name: "A", previous: .init(local: changed, remote: remote), created: created,
        for: owner, revision: revision))
    _ = try store.recordCloudRestore(
      p.id, name: "A", previous: original, created: created, for: owner, revision: revision)
    let updated = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertEqual(
      try updated.compare(
        local: .init(entries: [.init(name: "A", value: .file(local))], complete: true),
        remote: .init(entries: [.init(name: "A", value: .file(created))], complete: true)
      ).first?.value, .unchanged)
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

  func testConflictCopyPreviewBindsTheExactSiblingAndBothVersions() async throws {
    let name = "café.pdf"
    let pairID = UUID()
    let revision = UUID()
    let now = ContinuousClock.now
    func make(_ rows: [Row]) -> FolderSyncPreview {
      FolderSyncPreview(pairID: pairID, revision: revision, rows: rows, now: now)
    }
    func rows(
      phone: Decision.Local, cloud: Decision.Remote, occupied: String? = nil
    ) throws -> [Row] {
      var localEntries: [FolderSyncReview.Entry<Decision.Observation<Decision.Local>>] = [
        .init(name: name, value: .file(phone))
      ]
      if let occupied { localEntries.append(.init(name: occupied, value: .unverified)) }
      return try FolderSyncReview.compare(
        local: .init(entries: localEntries, complete: true),
        remote: .init(entries: [.init(name: name, value: .file(cloud))], complete: true),
        history: [], offerServerCopies: true)
    }
    let originalRows = try rows(phone: local, cloud: remote)
    let row = try XCTUnwrap(originalRows.first)
    guard case .offerServerCopy(let copy) = row.value else {
      return XCTFail("Expected a reviewed server copy")
    }
    let equivalent = Decision.ServerCopy(
      local: local, remote: remote,
      destinationName: copy.destinationName.decomposedStringWithCanonicalMapping)
    XCTAssertNotEqual(copy, equivalent)
    let forged = Row(name: name, value: .offerServerCopy(equivalent))
    XCTAssertNil(FolderSyncPreview.copy(for: forged))
    XCTAssertThrowsError(try make(originalRows).consume(forged, pairID: pairID, revision: revision))
    XCTAssertThrowsError(
      try make(originalRows).confirm(row, against: make(originalRows)))

    let changedLocal = try XCTUnwrap(Decision.Local(sha256: String(repeating: "b", count: 64)))
    let changedRemote = try XCTUnwrap(
      Decision.Remote(resourceID: remote.resourceID, etag: "\"new\""))
    let rejected = [
      try rows(phone: changedLocal, cloud: remote),
      try rows(phone: local, cloud: changedRemote),
      try rows(phone: local, cloud: remote, occupied: copy.destinationName),
      [forged],
    ]
    for refreshed in rejected {
      let preview = make(originalRows)
      XCTAssertEqual(
        try preview.consume(row, pairID: pairID, revision: revision), .saveServerCopy(copy))
      XCTAssertThrowsError(try preview.confirm(row, against: make(refreshed))) {
        XCTAssertEqual($0 as? FolderSyncPreview.Failure, .stale)
      }
    }
    let confirmed = make(originalRows)
    XCTAssertEqual(
      try confirmed.consume(row, pairID: pairID, revision: revision), .saveServerCopy(copy))
    XCTAssertNoThrow(try confirmed.confirm(row, against: make(originalRows)))
    XCTAssertThrowsError(try confirmed.confirm(row, against: make(originalRows)))
  }
}
