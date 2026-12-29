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

  func testNestedSyncKeepsExactReceiptsAndRejectsReplacedOrMovedFolders() async throws {
    let disk = try fixture()
    let owner = account()
    let pair = try pair(owner)
    try disk.addSyncPair(pair, for: owner)
    let revision = try XCTUnwrap(disk.syncPairs(for: owner).revision)
    let album = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    let trip = try album.appending(name: "Trip", localID: siblingIdentity, remoteID: "trip")
    let baseline = Decision.Baseline(local: local, remote: remote)
    let saved = try disk.recordSync(
      pair.id, name: "a", verified: baseline, for: owner, revision: revision, path: trip)
    let opened = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    let phone = FolderSyncReview.Inventory<Decision.Local>(
      entries: [.init(name: "a", value: .file(local))], complete: true)
    let missing = FolderSyncReview.Inventory<Decision.Remote>(entries: [], complete: true)
    let server = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [.init(name: "a", value: .file(remote))], complete: true)
    XCTAssertEqual(
      try opened.compare(local: phone, remote: server, path: trip).first?.value, .unchanged)
    XCTAssertEqual(
      try opened.compare(local: phone, remote: missing, path: trip).first?.value,
      .conflict(.previousCopyMissing))
    for path in [FolderSyncPath(), album] {
      XCTAssertEqual(
        try opened.compare(local: phone, remote: missing, path: path).first?.value,
        .suggestUpload(source: local, destination: nil))
    }
    XCTAssertEqual(
      try opened.compare(
        local: .init(entries: [.init(name: "album", value: .file(local))], complete: true),
        remote: missing
      ).first?.value, .conflict(.occupied))
    for path in [
      try album.appending(name: "Trip", localID: siblingIdentity, remoteID: "replacement"),
      try album.appending(name: "trip", localID: rootIdentity, remoteID: "replacement"),
      try FolderSyncPath().appending(name: "Other", localID: childIdentity, remoteID: "other"),
    ] {
      XCTAssertThrowsError(try opened.compare(local: phone, remote: server, path: path))
      XCTAssertThrowsError(
        try disk.recordSync(
          pair.id, name: "a", verified: nil, for: owner, revision: saved, path: path))
    }
    XCTAssertEqual(try disk.syncPairs(for: owner).revision, saved)
    let pending = try disk.recordSync(
      pair.id, name: "a", verified: nil, for: owner, revision: saved, path: album)
    let later = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    XCTAssertNotEqual(pending, saved)
    XCTAssertEqual(
      try later.compare(local: phone, remote: missing, path: album).first?.value,
      .conflict(.interruptedDownload))
    XCTAssertEqual(
      try later.compare(local: phone, remote: server, path: trip).first?.value, .unchanged)
  }

  func testNestedDirectoryIdentityIsReservedAcrossProviderPathsAndAccounts() async throws {
    let disk = try fixture()
    let first = account()
    let second = account()
    let saved = try pair(first)
    try disk.addSyncPair(saved, for: first)
    let revision = try XCTUnwrap(disk.syncPairs(for: first).revision)
    let album = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    let trip = try album.appending(name: "Trip", localID: siblingIdentity, remoteID: "trip")
    let otherPath = [childIdentity, root, sibling]
    try disk.requireFreeLocalFolder(otherPath, account: second)
    _ = try disk.recordSync(
      saved.id, name: "pending", verified: nil, for: first, revision: revision, path: trip)
    XCTAssertThrowsError(try disk.requireFreeLocalFolder(otherPath, account: second))
    XCTAssertThrowsError(
      try disk.requireFreeLocalFolder([siblingIdentity, root, sibling], account: second))
    XCTAssertThrowsError(
      try disk.requireFreeLocalFolder([rootIdentity, root, sibling], account: second, path: album))
    try disk.requireFreeLocalFolder(saved.lineage, account: first, excluding: saved.id, path: trip)
    let now = try XCTUnwrap(disk.syncPairs(for: first).revision)
    try disk.forgetSyncPair(saved.id, for: first, revision: now)
    try disk.requireFreeLocalFolder(otherPath, account: second)
  }

  func testFullPairKeepsUntrackedFoldersBrowsableWithoutOfferingTransfers() async throws {
    struct Branch: Encodable {
      let path: FolderSyncPath
      let receipts: [String] = []
    }

    let disk = try fixture()
    let owner = account()
    let pair = try pair(owner)
    let encoder = JSONEncoder()
    let paths = try (0...256).map { index in
      let prefix = [UInt8(index >> 8), UInt8(truncatingIfNeeded: index)]
      let id = Data(prefix + Array(repeating: 0, count: 30))
      return try FolderSyncPath().appending(
        name: "Folder-\(index)", localID: id, remoteID: "dir-\(index)")
    }
    var wire = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encoder.encode(pair)) as? [String: Any])
    wire["branches"] = try JSONSerialization.jsonObject(
      with: encoder.encode(paths.prefix(255).map { Branch(path: $0) }))
    let seeded = try JSONDecoder().decode(
      FolderSyncPair.self, from: JSONSerialization.data(withJSONObject: wire))
    try disk.addSyncPair(seeded, for: owner)

    let phone = FolderSyncReview.Inventory<Decision.Local>(
      entries: [
        .init(name: "Upload", value: .file(local)), .init(name: "Both", value: .file(local)),
        .init(name: "Child", value: .nonFile),
      ], complete: true)
    let cloud = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [
        .init(name: "Download", value: .file(remote)), .init(name: "Both", value: .file(remote)),
        .init(name: "Child", value: .nonFile),
      ], complete: true)
    let before = try seeded.compare(local: phone, remote: cloud, path: paths[255])
    XCTAssertEqual(before.compactMap(FolderSyncPreview.copy(for:)).count, 3)
    XCTAssertEqual(before.compactMap(\.match).count, 1)

    let saved = try disk.syncPairs(for: owner)
    let baseline = Decision.Baseline(local: local, remote: remote)
    let fullRevision = try disk.recordSync(
      pair.id, name: "Accepted", verified: baseline, for: owner,
      revision: try XCTUnwrap(saved.revision), path: paths[255])
    let full = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    let blocked = try full.compare(local: phone, remote: cloud, path: paths[256])
    XCTAssertTrue(blocked.compactMap(FolderSyncPreview.copy(for:)).isEmpty)
    XCTAssertTrue(blocked.compactMap(\.match).isEmpty)
    XCTAssertEqual(blocked.first { $0.name == "Child" }?.value, .matchingFolder)
    XCTAssertThrowsError(
      try disk.recordSync(
        pair.id, name: "Rejected", verified: baseline, for: owner,
        revision: fullRevision, path: paths[256]))
    XCTAssertEqual(try disk.syncPairs(for: owner).revision, fullRevision)

    for path in [FolderSyncPath(), paths[0], paths[255]] {
      let rows = try full.compare(local: phone, remote: cloud, path: path)
      XCTAssertEqual(rows.compactMap(FolderSyncPreview.copy(for:)).count, 3)
    }
    XCTAssertNoThrow(
      try disk.recordSync(
        pair.id, name: "Another", verified: baseline, for: owner,
        revision: fullRevision, path: paths[255]))
  }

  func testMissingFolderProposalsRequireExactSpellingIdentityAndOneReview() async throws {
    let pair = try pair(account())
    let revision = UUID()
    let device = Row(name: "Album", value: .missingOnDevice)
    let cloud = Row(name: "Trip", value: .missingInCloud)
    func preview(_ rows: [Row]) -> FolderSyncPreview {
      FolderSyncPreview(pairID: pair.id, revision: revision, rows: rows)
    }
    let initial = preview([device, cloud])
    XCTAssertEqual(initial.missingFolders.count, 2)
    XCTAssertTrue(initial.newFiles.isEmpty)
    XCTAssertTrue(initial.matchCandidates.isEmpty)
    XCTAssertNil(FolderSyncPreview.copy(for: device))
    XCTAssertNil(FolderSyncPreview.copy(for: cloud))
    let photo = try initial.proposal(for: device, source: .cloud(Data("photos".utf8)))
    let trip = try initial.proposal(for: cloud, source: .device(childIdentity))
    try pair.requireNewFolder(photo, in: .init())
    try pair.requireNewFolder(trip, in: .init())
    for id in [Data(" ".utf8), Data([0xff]), Data("a\nb".utf8), Data("root".utf8)] {
      let invalid = try initial.proposal(for: device, source: .cloud(id))
      XCTAssertThrowsError(try pair.requireNewFolder(invalid, in: .init()))
    }
    XCTAssertThrowsError(try initial.proposal(for: cloud, source: .cloud(Data("photos".utf8))))
    let unrelated = preview([device, cloud])
    XCTAssertThrowsError(try unrelated.consumeFolder(photo, against: preview([device])))
    try initial.consumeFolder(photo, against: preview([device, cloud]))
    XCTAssertThrowsError(try initial.consumeFolder(trip, against: preview([cloud])))
    for change in [
      Row(name: "album", value: .missingOnDevice), Row(name: "Album", value: .matchingFolder),
      Row(name: "Album", value: .missingInCloud), Row(name: "Album", value: .awaitingVerification),
    ] {
      let review = preview([device])
      let choice = try review.proposal(for: device, source: .cloud(Data("photos".utf8)))
      XCTAssertThrowsError(try review.consumeFolder(choice, against: preview([change])))
    }
  }

  func testGroupedFoldersConsumeOnlySelectedRowsInComparisonOrder() throws {
    let id = UUID()
    let revision = UUID()
    let album = Row(name: "Album", value: .missingOnDevice)
    let trip = Row(name: "Trip", value: .missingInCloud)
    let file = newDownload("cover", id: "file", size: 2)
    let rows = [album, file, Row(name: "Other", value: .missingOnDevice), trip]
    let review = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    let albumChoice = try review.proposal(for: album, source: .cloud(Data("album".utf8)))
    let tripChoice = try review.proposal(for: trip, source: .device(childIdentity))
    let earlier = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    let approved = try review.consumeFolders(
      [tripChoice, albumChoice], pairID: id, revision: revision)
    XCTAssertEqual(approved.map(\.id), [albumChoice.id, tripChoice.id])
    XCTAssertThrowsError(try earlier.recheckFolder(approved[0]))
    let staleCheck = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    let rechecked = try staleCheck.recheckFolder(approved[0])
    XCTAssertThrowsError(try staleCheck.consumeFolder(rechecked, against: earlier))
    XCTAssertThrowsError(try review.consume(file, pairID: id, revision: revision))
    XCTAssertThrowsError(try review.consumeFolders([tripChoice], pairID: id, revision: revision))
    let current = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    XCTAssertThrowsError(try current.recheckFolder(albumChoice))
    let rebound = try current.recheckFolder(approved[0])
    XCTAssertNotEqual(rebound.id, albumChoice.id)
    XCTAssertEqual(rebound.name, album.name)
    XCTAssertEqual(rebound.source, albumChoice.source)
    try current.consumeFolder(
      rebound, against: FolderSyncPreview(pairID: id, revision: revision, rows: rows))
    XCTAssertThrowsError(try current.recheckFolder(approved[1]))
    let next = FolderSyncPreview(pairID: id, revision: UUID(), rows: [trip])
    XCTAssertEqual(try next.recheckFolder(approved[1]).source, tripChoice.source)
  }

  func testGroupedFoldersRefuseEmptyOverLimitDuplicateAndForeignProposals() throws {
    let rows = (0..<9).map { Row(name: "Folder-\($0)", value: .missingOnDevice) }
    let id = UUID()
    let revision = UUID()
    func review() -> FolderSyncPreview {
      FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    }
    for count in [0, 8, 9] {
      let preview = review()
      let choices = try rows.prefix(count).map {
        try preview.proposal(for: $0, source: .cloud(Data($0.name.utf8)))
      }
      if count == 8 {
        XCTAssertEqual(try preview.consumeFolders(choices, pairID: id, revision: revision).count, 8)
      } else {
        XCTAssertThrowsError(try preview.consumeFolders(choices, pairID: id, revision: revision))
      }
    }
    for mode in ["duplicate", "name", "source", "foreign", "pair", "revision", "invalid"] {
      let preview = review()
      let first = try preview.proposal(for: rows[0], source: .cloud(Data("one".utf8)))
      let other = mode == "foreign" ? review() : preview
      let second = try other.proposal(
        for: rows[mode == "name" ? 0 : 1],
        source: mode == "source"
          ? first.source : .cloud(mode == "invalid" ? Data() : Data("two".utf8)))
      XCTAssertThrowsError(
        try preview.consumeFolders(
          [first, mode == "duplicate" ? first : second],
          pairID: mode == "pair" ? UUID() : id, revision: mode == "revision" ? UUID() : revision),
        mode)
      XCTAssertThrowsError(try preview.consumeFolders([first], pairID: id, revision: revision))
    }
  }

  func testGroupedFolderRecheckBindsExactParentNameDirectionAndDeadline() throws {
    let id = UUID()
    let revision = UUID()
    let path = try FolderSyncPath().appending(
      name: "Album", localID: folderIdentity, remoteID: "album")
    let replaced = try FolderSyncPath().appending(
      name: "Album", localID: folderIdentity, remoteID: "new")
    let row = Row(name: "Trip", value: .missingInCloud)
    let preview = FolderSyncPreview(pairID: id, revision: revision, rows: [row], path: path)
    let choice = try preview.proposal(for: row, source: .device(childIdentity))
    let approved = try XCTUnwrap(
      preview.consumeFolders([choice], pairID: id, revision: revision).first)
    for fresh in [
      FolderSyncPreview(pairID: UUID(), revision: revision, rows: [row], path: path),
      FolderSyncPreview(pairID: id, revision: revision, rows: [row], path: replaced),
      FolderSyncPreview(
        pairID: id, revision: revision, rows: [row], path: path,
        now: .now.advanced(by: .seconds(-181))),
      FolderSyncPreview(
        pairID: id, revision: revision, rows: [row], path: path,
        pendingNames: [Data(row.name.utf8)]),
    ] {
      XCTAssertThrowsError(try fresh.recheckFolder(approved))
    }
    for rows in [
      [Row(name: "Trip", value: .missingOnDevice)], [Row(name: "Trip", value: .matchingFolder)],
      [Row(name: "trip", value: .missingInCloud)], [row, Row(name: "TRIP", value: .unchanged)],
      [row, Row(name: ".Trip.icloud", value: .awaitingVerification)],
    ] {
      let fresh = FolderSyncPreview(pairID: id, revision: revision, rows: rows, path: path)
      XCTAssertThrowsError(try fresh.recheckFolder(approved))
    }
    for identity in [folderIdentity, Data([1])] {
      let fresh = FolderSyncPreview(pairID: id, revision: revision, rows: [row], path: path)
      let alias = try fresh.proposal(for: row, source: .device(identity))
      XCTAssertThrowsError(try fresh.consumeFolders([alias], pairID: id, revision: revision))
    }
  }

  func testEmptyFolderHistoryBlocksRecreationAndMovedIdentities() async throws {
    let disk = try fixture()
    let owner = account()
    let original = try pair(owner)
    try disk.addSyncPair(original, for: owner)
    let revision = try XCTUnwrap(disk.syncPairs(for: owner).revision)
    let path = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    let changed = try disk.recordCreatedSyncFolder(
      original.id, path: path, for: owner, revision: revision)
    XCTAssertNotEqual(changed, revision)
    XCTAssertThrowsError(
      try disk.recordCreatedSyncFolder(
        original.id, path: path, for: owner, revision: changed))
    XCTAssertThrowsError(
      try disk.recordCreatedSyncFolder(
        original.id, path: .init(), for: owner, revision: changed))
    XCTAssertThrowsError(
      try disk.recordCreatedSyncFolder(
        original.id, path: path, for: owner, revision: revision))
    let saved = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    XCTAssertNil(saved.lastVerifiedCopy)
    let rows = try saved.compare(
      local: .init(
        entries: [
          .init(name: "Album", value: .nonFile),
          .init(name: "Renamed", value: .nonFile),
        ], complete: true),
      remote: .init(entries: [.init(name: "Moved", value: .nonFile)], complete: true))
    XCTAssertEqual(rows.map(\.value), [.conflict(.occupied), .missingOnDevice, .missingInCloud])
    let preview = FolderSyncPreview(pairID: original.id, revision: changed, rows: rows)
    let moved = try preview.proposal(for: rows[1], source: .cloud(Data("album".utf8)))
    let renamed = try preview.proposal(for: rows[2], source: .device(childIdentity))
    XCTAssertThrowsError(try saved.requireNewFolder(moved, in: .init()))
    XCTAssertThrowsError(try saved.requireNewFolder(renamed, in: .init()))
    XCTAssertEqual(try disk.syncPairs(for: owner).revision, changed)
  }

  private func newUpload(_ name: String, id: Data?, size: Int64?) -> Row {
    let file = Decision.Local(sha256: local.sha256, size: size)!
    let version = id.map { file.identified(by: $0) } ?? file
    return Row(name: name, value: .suggestUpload(source: version, destination: nil))
  }

  private func newDownload(_ name: String, id: String, size: Int64?) -> Row {
    let version = Decision.Remote(resourceID: id, etag: remote.etag, size: size)!
    return Row(name: name, value: .suggestDownload(source: version, preserving: nil))
  }

  private func subfolderReview(
    _ preview: FolderSyncPreview, album: [Row], trip: [Row]
  ) async throws -> FolderSyncPreview.SubfolderReview {
    try await preview.reviewMatchingSubfolders(localRoots: [rootIdentity], remoteRoots: ["root"]) {
      parent, name in
      let first = parent.path.steps.isEmpty
      let path = try parent.path.appending(
        name: name, localID: first ? self.folderIdentity : self.childIdentity,
        remoteID: first ? "album" : "trip")
      return FolderSyncPreview(
        pairID: preview.pairID, revision: preview.revision,
        rows: first ? album + [Row(name: "Trip", value: .matchingFolder)] : trip, path: path)
    }
  }

  private var groupedOriginals: [Data: Decision.Baseline] {
    [
      Data("upload".utf8): .init(local: local, remote: remote),
      Data("download".utf8): .init(
        local: local, remote: Decision.Remote(resourceID: "second", etag: remote.etag)!),
    ]
  }

  private func groupedEdits(
    uploadID: Data? = nil, uploadSize: Int64? = 1, previousSize: Int64? = 8,
    localID: Data? = nil, localSize: Int64? = 3, serverSize: Int64? = 4,
    bothChanged: Bool = false, repeatSibling: Bool = false
  ) throws -> [Row] {
    let edited = String(repeating: "b", count: 64)
    let upload = Decision.Local(sha256: edited, size: uploadSize)!
      .identified(by: uploadID ?? folderIdentity)
    let device = Decision.Local(sha256: bothChanged ? edited : local.sha256, size: localSize)!
      .identified(by: localID ?? siblingIdentity)
    let previous = Decision.Remote(
      resourceID: remote.resourceID, etag: remote.etag, size: previousSize)!
    let cloud = Decision.Remote(resourceID: "second", etag: "\"changed\"", size: serverSize)!
    let copies: [FolderSyncReview.Entry<Decision.Baseline>] =
      repeatSibling
      ? [.init(name: "download", value: .init(local: upload, remote: cloud))] : []
    let rows = try FolderSyncReview.compare(
      local: .init(
        entries: [
          .init(name: "upload", value: .file(upload)),
          .init(name: "download", value: .file(device)),
        ], complete: true),
      remote: .init(
        entries: [
          .init(name: "upload", value: .file(previous)),
          .init(name: "download", value: .file(cloud)),
        ], complete: true),
      history: groupedOriginals.map {
        .init(
          name: String(decoding: $0.key, as: UTF8.self),
          value: .init(baseline: $0.value, pendingDownload: false))
      },
      offerServerCopies: true, serverCopies: copies, offerLocalEdits: true)
    return rows.sorted { $0.name > $1.name }
  }

  func testReviewedEditsPersistUncertaintyWithoutEnablingAutomaticEdits() throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let path = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    var revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    for (key, baseline) in groupedOriginals {
      revision = try store.recordSync(
        saved.id, name: String(decoding: key, as: UTF8.self), verified: baseline, for: owner,
        revision: revision, path: path)
    }
    let paired = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertEqual(try paired.verifiedOriginals(in: path), groupedOriginals)
    XCTAssertTrue(try paired.eligibleCloudEdits(in: path).isEmpty)
    for row in try groupedEdits() {
      let copy = try XCTUnwrap(FolderSyncPreview.copy(for: row))
      let old = revision
      revision = try store.beginReviewedEdit(
        saved.id, name: row.name, copy: copy, grouped: true, for: owner, revision: old, path: path)
      for stale in [old, revision] {
        XCTAssertThrowsError(
          try store.beginReviewedEdit(
            saved.id, name: row.name, copy: copy, grouped: true, for: owner,
            revision: stale, path: path))
      }
    }
    let reopened = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertFalse(reopened.syncsEdits)
    XCTAssertNil(reopened.automaticDownloads)
    XCTAssertTrue(try reopened.verifiedOriginals(in: path).isEmpty)
    XCTAssertTrue(try reopened.pendingFileNames(in: .init()).isEmpty)
    XCTAssertEqual(try reopened.pendingFileNames(in: path), Set(groupedOriginals.keys))
    let enabled = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: revision, syncEdits: true,
      includeMatchingSubfolders: true)
    let scheduled = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(try scheduled.eligibleCloudEdits(in: path).isEmpty)
    let row = try XCTUnwrap(groupedEdits().first)
    let copy = try XCTUnwrap(FolderSyncPreview.copy(for: row))
    let retried = try store.beginReviewedEdit(
      saved.id, name: row.name, copy: copy, grouped: false, for: owner,
      revision: enabled, path: path)
    XCTAssertNotEqual(retried, enabled)
    XCTAssertThrowsError(
      try store.beginReviewedEdit(
        saved.id, name: row.name, copy: .download(remote), grouped: true, for: owner,
        revision: retried, path: path))
  }

  func testGroupedEditsNeedSelectionAndRecheckBothOriginals() throws {
    let rows = try groupedEdits()
    let id = UUID()
    let revision = UUID()
    func preview(_ current: [Row], pending: Set<Data> = []) -> FolderSyncPreview {
      FolderSyncPreview(
        pairID: id, revision: revision, rows: current,
        pendingNames: pending, verifiedOriginals: groupedOriginals)
    }
    let review = preview(rows)
    let batch = try XCTUnwrap(review.directBatch)
    XCTAssertEqual(batch.choices.map(\.bytes), [8, 4])
    XCTAssertEqual(batch.bytes, 12)
    XCTAssertTrue(review.newFiles.isEmpty)
    let selected = try review.consumeSelectedNewFiles(
      batch, selected: Set(batch.choices.map(\.id)), pairID: id, revision: revision)
    let pending = try XCTUnwrap(selected.first?.rows)
    func next(_ fresh: FolderSyncPreview, strict: Bool = true) throws -> FolderSyncPreview.Copy {
      try fresh.consumeNextNewFile(
        pending[...], pairID: id, revision: revision,
        deadline: batch.expires, requireIdentity: strict)
    }
    guard case .uploadEdit = try next(preview(rows)),
      case .saveServerCopy(let copy) = try preview(rows).consumeNextNewFile(
        pending.dropFirst(), pairID: id, revision: revision, deadline: batch.expires,
        requireIdentity: true)
    else { return XCTFail("Expected two different reviewed edit actions") }
    XCTAssertThrowsError(try next(preview(rows), strict: false))
    XCTAssertThrowsError(try next(preview(rows, pending: [Data("download".utf8)])))
    for changed in try [
      groupedEdits(uploadID: childIdentity), groupedEdits(uploadSize: 2),
      groupedEdits(previousSize: 7), groupedEdits(localID: childIdentity),
      groupedEdits(localSize: 5), groupedEdits(serverSize: 6),
      groupedEdits(bothChanged: true), groupedEdits(repeatSibling: true),
    ] {
      XCTAssertThrowsError(try next(preview(changed)))
    }
    for collision in [copy.destinationName.uppercased(), ".\(copy.destinationName).icloud"] {
      let occupied = rows + [Row(name: collision, value: .unchanged)]
      XCTAssertNil(preview(occupied).directBatch)
      XCTAssertThrowsError(try next(preview(occupied)))
    }
  }

  func testGroupedEditsExcludeConflictsPendingRestoresAndMissingEvidence() throws {
    let rows = try groupedEdits()
    let fresh = [
      newDownload("new", id: "new", size: 1),
      newUpload("another", id: childIdentity, size: 1),
    ]
    func choices(_ current: [Row], originals: [Data: Decision.Baseline], pending: Set<Data> = [])
      -> [String]?
    {
      FolderSyncPreview(
        pairID: UUID(), revision: UUID(), rows: current + fresh,
        pendingNames: pending, verifiedOriginals: originals
      )
      .directBatch?.choices.map { $0.row.name }
    }
    let names = fresh.map(\.name)
    XCTAssertEqual(choices(rows, originals: [:]), names)
    XCTAssertEqual(
      choices(rows, originals: groupedOriginals, pending: Set(groupedOriginals.keys)), names)
    let old = Decision.Baseline(local: local, remote: remote)
    XCTAssertEqual(
      choices(
        [
          Row(name: "back", value: .offerDeviceRestore(old)),
          Row(name: "restore", value: .offerCloudRestore(old)),
        ],
        originals: groupedOriginals), names)
    for unsafe in try [
      groupedEdits(bothChanged: true), groupedEdits(repeatSibling: true),
      groupedEdits(localSize: nil), groupedEdits(serverSize: nil),
    ] {
      XCTAssertEqual(choices(unsafe, originals: groupedOriginals), ["upload"] + names)
    }
    for unsafe in try [
      groupedEdits(uploadSize: 0), groupedEdits(previousSize: nil),
      groupedEdits(previousSize: 128 * 1024 * 1024 + 1),
    ] {
      XCTAssertEqual(choices(unsafe, originals: groupedOriginals), ["download"] + names)
    }
    XCTAssertNil(choices(try groupedEdits(localID: folderIdentity), originals: groupedOriginals))
    XCTAssertNil(
      choices(rows + [newDownload("alias", id: "file", size: 1)], originals: groupedOriginals))
  }

  func testSubfolderEditsRequireExplicitChoiceAndKeepNewFilesSeparate() async throws {
    let id = UUID()
    let revision = UUID()
    let album = Row(name: "Album", value: .matchingFolder)
    let rows = try groupedEdits() + [newDownload("new", id: "fresh", size: 1)]
    let preview = FolderSyncPreview(pairID: id, revision: revision, rows: [album])
    let review = try await preview.reviewMatchingSubfolders(
      localRoots: [rootIdentity], remoteRoots: ["root"]
    ) { parent, name in
      let path = try parent.path.appending(
        name: name, localID: self.childIdentity, remoteID: "album")
      return FolderSyncPreview(
        pairID: id, revision: revision, rows: rows, path: path,
        verifiedOriginals: self.groupedOriginals)
    }
    let batch = try XCTUnwrap(review.batch)
    XCTAssertEqual(batch.count, 3)
    XCTAssertThrowsError(try preview.consumeSubfolderBatch(batch, pairID: id, revision: revision))
    let selected = try preview.consumeSelectedNewFiles(
      batch, selected: [batch.choices[2].id], pairID: id, revision: revision)
    XCTAssertEqual(selected.first?.path.steps.last?.name, "Album")
    XCTAssertEqual(selected.first?.rows.map(\.name), ["new"])
  }

  func testSelectedNewFilesAreOrderedByReviewAndConsumeUncheckedRows() throws {
    let rows = [
      newUpload("local", id: siblingIdentity, size: 5),
      newDownload("skip", id: "skip", size: 0),
      newDownload("remote", id: "remote", size: 3),
    ]
    let preview = FolderSyncPreview(pairID: UUID(), revision: UUID(), rows: rows)
    let batch = try XCTUnwrap(preview.directBatch)
    let choices = batch.choices
    XCTAssertEqual(choices.map(\.id), batch.choices.map(\.id))
    let result = try preview.consumeSelectedNewFiles(
      batch, selected: [choices[2].id, choices[0].id], pairID: preview.pairID,
      revision: preview.revision)
    XCTAssertEqual(result.map(\.path), [preview.path])
    XCTAssertEqual(result.first?.rows.map(\.name), ["local", "remote"])
    XCTAssertThrowsError(
      try preview.consumeSelectedNewFiles(
        batch, selected: [choices[1].id], pairID: preview.pairID, revision: preview.revision))
    XCTAssertThrowsError(
      try preview.consume(rows[1], pairID: preview.pairID, revision: preview.revision))
  }

  func testSelectedNewFilesRejectEmptyMixedExpiredAndWrongRevision() throws {
    let rows = [newDownload("A", id: "a", size: 1), newDownload("B", id: "b", size: 1)]
    let id = UUID()
    let revision = UUID()
    let previous = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    let stale = try XCTUnwrap(previous.directBatch?.choices.first)
    for mode in ["empty", "mixed", "expired", "pair", "revision"] {
      let preview = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
      let batch = try XCTUnwrap(preview.directBatch)
      var selection = Set<FolderSyncPreview.NewFileChoice.ID>()
      if mode != "empty" { selection.insert(batch.choices[0].id) }
      if mode == "mixed" { selection.insert(stale.id) }
      XCTAssertThrowsError(
        try preview.consumeSelectedNewFiles(
          batch, selected: selection, pairID: mode == "pair" ? UUID() : id,
          revision: mode == "revision" ? UUID() : revision,
          now: mode == "expired" ? batch.expires : .now), mode)
    }
  }

  func testSelectionTargetsOnlyOneOfTwoSameNamedChildrenAndRejectsRescan() async throws {
    let id = UUID()
    let revision = UUID()
    let preview = FolderSyncPreview(
      pairID: id, revision: revision,
      rows: [
        Row(name: "Album", value: .matchingFolder), newDownload("notes", id: "root-file", size: 1),
        newDownload("manual", id: "manual", size: 2),
      ])
    let album = [newDownload("notes", id: "album-file", size: 1)]
    let trip = [newUpload("notes", id: siblingIdentity, size: 1)]
    let first = try await subfolderReview(preview, album: album, trip: trip)
    let second = try await subfolderReview(preview, album: album, trip: trip)
    let old = try XCTUnwrap(first.batch)
    let current = try XCTUnwrap(second.batch)
    XCTAssertThrowsError(
      try preview.consumeSelectedNewFiles(
        old, selected: [old.choices[1].id], pairID: id, revision: revision))
    let groups = try preview.consumeSelectedNewFiles(
      current, selected: [current.choices[1].id], pairID: id, revision: revision)
    XCTAssertEqual(groups.map { $0.path.steps.map(\.name) }, [["Album", "Trip"]])
    XCTAssertEqual(groups.first?.rows.map(\.name), ["notes"])
    XCTAssertEqual(groups.first?.rows.first?.value, trip[0].value)
    XCTAssertThrowsError(try preview.consumeNewFiles(pairID: id, revision: revision))
  }

  func testSelectionOmitsPendingDownloadsWithoutDisablingIndividualReview() throws {
    var pair = try pair(account())
    try pair.record(name: "retry", verified: nil)
    let pending = try pair.pendingFileNames(in: .init())
    let child = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    XCTAssertTrue(try pair.pendingFileNames(in: child).isEmpty)
    let retry = newDownload("retry", id: "interrupted", size: 4)
    let rows = [
      retry, newDownload("new", id: "new", size: 2),
      newUpload("fresh", id: siblingIdentity, size: 3),
    ]
    let preview = FolderSyncPreview(
      pairID: pair.id, revision: UUID(), rows: rows, pendingNames: pending)
    XCTAssertEqual(preview.directBatch?.choices.map { $0.row.name }, ["new", "fresh"])
    XCTAssertEqual(preview.newFiles.map(\.name), ["new", "fresh"])
    XCTAssertNoThrow(try preview.consume(retry, pairID: pair.id, revision: preview.revision))
  }

  func testDirectSelectionRefusesUnknownAliasedAndOversizedSources() {
    let good = newDownload("file", id: "one", size: 1)
    for bad in [
      newUpload("other", id: nil, size: 1), newDownload("other", id: "one", size: 1),
      newDownload("other", id: "two", size: nil),
      newDownload("other", id: "two", size: 128 * 1024 * 1024 + 1),
    ] {
      XCTAssertNil(
        FolderSyncPreview(pairID: UUID(), revision: UUID(), rows: [good, bad]).directBatch)
    }
    let many = (0..<257).map { newDownload("item\($0)", id: "id\($0)", size: 1) }
    XCTAssertNil(FolderSyncPreview(pairID: UUID(), revision: UUID(), rows: many).directBatch)
  }

  func testLargeDirectComparisonCanSelectLastFileWithoutApprovingTheRest() throws {
    let id = UUID()
    let revision = UUID()
    let rows = (0..<256).map { newDownload("item\($0)", id: "id\($0)", size: 1) }
    let preview = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    let batch = try XCTUnwrap(preview.directBatch)
    XCTAssertEqual(batch.count, 256)
    XCTAssertFalse(batch.canSelectAll)
    XCTAssertFalse(batch.permits(Set(batch.choices.prefix(9).map(\.id))))
    let ids = Set(batch.choices.suffix(8).map(\.id))
    XCTAssertTrue(batch.permits(ids))
    XCTAssertTrue(batch.availableAdditions(to: ids).isEmpty)
    XCTAssertEqual(batch.availableAdditions(to: []).count, 256)
    XCTAssertEqual(batch.availableAdditions(to: Set(ids.dropFirst())).count, 249)
    let groups = try preview.consumeSelectedNewFiles(
      batch, selected: ids, pairID: id, revision: revision)
    XCTAssertEqual(groups.flatMap { $0.rows.map(\.name) }, rows.suffix(8).map(\.name))
  }

  func testCopyRejectsEntireOverBudgetSelectionAndNeverSilentlyTruncates() async throws {
    let limit: Int64 = 128 * 1024 * 1024
    let first = newUpload("A", id: siblingIdentity, size: limit)
    let extras = (0..<8).map { newDownload("item\($0)", id: "id\($0)", size: 0) }
    let oneMore = [newDownload("extra", id: "extra", size: 1)]
    for others in [extras, oneMore] {
      let id = UUID()
      let revision = UUID()
      let preview = FolderSyncPreview(
        pairID: id, revision: revision, rows: [Row(name: "Album", value: .matchingFolder)])
      let review = try await subfolderReview(preview, album: [first], trip: others)
      let batch = try XCTUnwrap(review.batch)
      XCTAssertEqual(batch.count, 1 + others.count)
      XCTAssertFalse(batch.canSelectAll)
      XCTAssertTrue(batch.permits([batch.choices[0].id]))
      let additions = batch.availableAdditions(to: [batch.choices[0].id])
      XCTAssertEqual(additions, Set(batch.choices.filter { $0.bytes == 0 }.map(\.id)))
      XCTAssertFalse(batch.permits(Set(batch.choices.map(\.id))))
      XCTAssertThrowsError(
        try preview.consumeSubfolderBatch(batch, pairID: id, revision: revision))
      XCTAssertThrowsError(
        try preview.consumeSelectedNewFiles(
          batch, selected: [batch.choices[0].id], pairID: id, revision: revision))
    }
  }

  func testGroupedSubfolderReviewConsumesSharedRootOnceAndOnlySelectsNewFiles() async throws {
    let id = UUID()
    let revision = UUID()
    let original = newDownload("root.txt", id: "original", size: 1)
    let rootRows = [original, Row(name: "Album", value: .matchingFolder)]
    let preview = FolderSyncPreview(pairID: id, revision: revision, rows: rootRows)
    let baseline = Decision.Baseline(local: local, remote: remote)
    let album = [
      newUpload("photo", id: siblingIdentity, size: 8),
      Row(name: "old", value: .offerDeviceRestore(baseline)),
      Row(name: "edit", value: .suggestUpload(source: local, destination: remote)),
      Row(name: "pending", value: .conflict(.interruptedDownload)),
    ]
    let trip = [newDownload("photo", id: "cloud", size: 2)]
    let first = try await subfolderReview(preview, album: album, trip: trip)
    let stale = try XCTUnwrap(first.batch)
    let review = try await subfolderReview(preview, album: album, trip: trip)
    let batch = try XCTUnwrap(review.batch)
    XCTAssertEqual(batch.bytes, 10)
    XCTAssertEqual(batch.count, 2)
    XCTAssertEqual(review.summaries.map(\.actions), [2, 1])
    XCTAssertThrowsError(try preview.consumeSubfolderBatch(stale, pairID: id, revision: revision))
    let unrelated = FolderSyncPreview(pairID: id, revision: revision, rows: rootRows)
    XCTAssertThrowsError(try unrelated.consumeSubfolderBatch(batch, pairID: id, revision: revision))
    let groups = try preview.consumeSubfolderBatch(batch, pairID: id, revision: revision)
    XCTAssertEqual(groups.map { $0.path.steps.map(\.name) }, [["Album"], ["Album", "Trip"]])
    XCTAssertEqual(groups.map { $0.rows.map(\.name) }, [["photo"], ["photo"]])
    XCTAssertThrowsError(try preview.consumeSubfolderBatch(batch, pairID: id, revision: revision))
    XCTAssertThrowsError(try preview.consume(original, pairID: id, revision: revision))
  }

  func testGroupedSubfolderReviewRejectsInvalidBudgetOrAmbiguityWithoutTruncating() async throws {
    let preview = FolderSyncPreview(
      pairID: UUID(), revision: UUID(), rows: [Row(name: "Album", value: .matchingFolder)])
    let limit: Int64 = 128 * 1024 * 1024
    let first = newUpload("A", id: siblingIdentity, size: limit)
    let other = (1...7).map { newDownload("file\($0)", id: "id\($0)", size: 0) }
    let full = try await subfolderReview(preview, album: [first], trip: other)
    XCTAssertEqual(full.batch?.count, 8)
    XCTAssertEqual(full.batch?.bytes, limit)
    let invalid: [([Row], [Row])] = [
      ([first], [newDownload("large", id: "extra", size: limit + 1)]),
      ([first], [newDownload("unknown", id: "extra", size: nil)]),
      ([first], [newUpload("alias", id: siblingIdentity, size: 0)]),
      ([first], [newUpload("unidentified", id: nil, size: 0)]),
      ([first], [newUpload("unknown", id: child, size: nil)]),
      ([first, Row(name: "a", value: .unchanged)], []),
      ([first, Row(name: ".A.icloud", value: .awaitingVerification)], []),
      ([other[0]], [newDownload("alias", id: "id1", size: 0)]),
      ([], [newDownload("folder", id: "album", size: 0)]),
      ([], [newDownload("private.VAULT", id: "vault", size: 0)]),
      ([], []),
    ]
    for (album, trip) in invalid {
      let review = try await subfolderReview(preview, album: album, trip: trip)
      XCTAssertNil(review.batch)
      XCTAssertEqual(review.summaries.count, 2)
    }
  }

  func testGroupedSubfolderReviewRefusesExpiredOrChangedPair() async throws {
    for mode in ["expired", "id", "revision"] {
      let preview = FolderSyncPreview(
        pairID: UUID(), revision: UUID(), rows: [Row(name: "Album", value: .matchingFolder)])
      let review = try await subfolderReview(
        preview, album: [], trip: [newDownload("file", id: "test", size: 5)])
      let batch = try XCTUnwrap(review.batch)
      XCTAssertEqual(batch.count, 1)
      XCTAssertThrowsError(
        try preview.consumeSubfolderBatch(
          batch, pairID: mode == "id" ? UUID() : preview.pairID,
          revision: mode == "revision" ? UUID() : preview.revision,
          now: mode == "expired" ? batch.expires : .now))
      XCTAssertThrowsError(
        try preview.consumeSubfolderBatch(batch, pairID: preview.pairID, revision: preview.revision)
      )
    }
  }

  func testGroupedNewCopiesRecheckAllRemainingIdentitiesSizesAndPaths() throws {
    let id = UUID()
    let revision = UUID()
    let path = try FolderSyncPath().appending(
      name: "Trip", localID: childIdentity, remoteID: "trip")
    let upload = newUpload("b", id: siblingIdentity, size: 5)
    let download = newDownload("a", id: "server", size: 6)
    let selected = [download, upload]
    func consume(_ rows: [Row], at current: FolderSyncPath) throws -> FolderSyncPreview.Copy {
      let fresh = FolderSyncPreview(pairID: id, revision: revision, rows: rows, path: current)
      return try fresh.consumeNextNewFile(
        selected[...], pairID: id, revision: revision, deadline: fresh.expires, path: path,
        requireIdentity: true)
    }
    XCTAssertNoThrow(try consume(selected, at: path))
    XCTAssertThrowsError(try consume(selected, at: FolderSyncPath()))
    XCTAssertThrowsError(try consume([download, newUpload("b", id: child, size: 5)], at: path))
    XCTAssertThrowsError(
      try consume([download, newUpload("b", id: siblingIdentity, size: 6)], at: path))
    XCTAssertThrowsError(try consume([newDownload("a", id: "server", size: 5), upload], at: path))
    XCTAssertThrowsError(
      try consume(selected + [newDownload("alias", id: "server", size: 6)], at: path))
    XCTAssertThrowsError(try consume(selected + [Row(name: "B", value: .unchanged)], at: path))
  }

  func testSubfolderSummaryWalksExactPathsWithoutConsumingTheOriginalReview() async throws {
    let id = UUID()
    let revision = UUID()
    let upload = Row(name: "one.txt", value: .suggestUpload(source: local, destination: nil))
    let album = Row(name: "Album", value: .matchingFolder)
    let preview = FolderSyncPreview(pairID: id, revision: revision, rows: [album, upload])
    let summaries = try await preview.matchingSubfolders(
      localRoots: [rootIdentity], remoteRoots: ["root"]
    ) { parent, name in
      let first = parent.path.steps.isEmpty
      let path = try parent.path.appending(
        name: name, localID: first ? self.folderIdentity : self.childIdentity,
        remoteID: first ? "album" : "trip")
      return FolderSyncPreview(
        pairID: id, revision: revision,
        rows: first
          ? [upload, Row(name: "Trip", value: .matchingFolder)]
          : [
            Row(name: "two.txt", value: .unchanged),
            Row(name: "three.txt", value: .conflict(.occupied)),
          ],
        path: path)
    }
    XCTAssertEqual(summaries.map { $0.path.steps.map(\.name) }, [["Album"], ["Album", "Trip"]])
    XCTAssertEqual(summaries.map(\.actions), [1, 0])
    XCTAssertEqual(summaries.map(\.manualChecks), [0, 1])
    XCTAssertEqual(summaries.map(\.unchanged), [0, 1])
    XCTAssertEqual(
      try preview.consume(upload, pairID: id, revision: revision), .upload(local))
    do {
      _ = try await preview.matchingSubfolders(localRoots: [], remoteRoots: []) { _, _ in
        XCTFail("Consumed preview cannot start another scan")
        throw CancellationError()
      }
      XCTFail("Expected stale review")
    } catch FolderSyncPreview.Failure.stale {}
  }

  func testSubfolderSummaryRefusesAliasesReplacementsAndPartialResults() async throws {
    let id = UUID()
    let revision = UUID()
    let folders = ["A", "B"].map { Row(name: $0, value: .matchingFolder) }
    for failure in ["local", "cloud", "revision", "spelling", "listing", "consumed"] {
      let preview = FolderSyncPreview(pairID: id, revision: revision, rows: folders)
      var opened: [String] = []
      do {
        _ = try await preview.matchingSubfolders(
          localRoots: [rootIdentity], remoteRoots: ["root"]
        ) { _, name in
          opened.append(name)
          if name == "B", failure == "listing" { throw FolderSyncReview.Failure.incomplete }
          let path = try FolderSyncPath().appending(
            name: failure == "spelling" && name == "B" ? "b" : name,
            localID: name == "A" || failure == "local" ? self.folderIdentity : self.childIdentity,
            remoteID: failure == "cloud" ? "alias" : name)
          let child = FolderSyncPreview(
            pairID: id, revision: failure == "revision" && name == "B" ? UUID() : revision,
            rows: [], path: path)
          if failure == "consumed", name == "B" {
            _ = try? child.consumeNewFiles(pairID: id, revision: revision)
          }
          return child
        }
        XCTFail("Accepted partial or stale tree: \(failure)")
      } catch FolderSyncReview.Failure.incomplete {
        XCTAssertEqual(failure, "listing")
      } catch FolderSyncPreview.Failure.stale {
        XCTAssertNotEqual(failure, "listing")
      }
      XCTAssertEqual(opened, ["A", "B"])
    }
  }

  func testStoppingSubfolderScanDiscardsPendingChildren() async throws {
    let preview = FolderSyncPreview(
      pairID: UUID(), revision: UUID(),
      rows: ["First", "Second"].map { Row(name: $0, value: .matchingFolder) })
    let first = try FolderSyncPath().appending(
      name: "First", localID: folderIdentity, remoteID: "first")
    let scan = Task { @MainActor in
      try await preview.matchingSubfolders(localRoots: [], remoteRoots: []) { parent, name in
        XCTAssertEqual(name, "First")
        withUnsafeCurrentTask { $0?.cancel() }
        return FolderSyncPreview(
          pairID: parent.pairID, revision: parent.revision, rows: [], path: first)
      }
    }
    do {
      _ = try await scan.value
      XCTFail("Cancelled scan returned a partial summary")
    } catch is CancellationError {}
  }

  func testSubfolderSummaryBoundsTraversalBeforeOpeningMoreFolders() async throws {
    let folders = (0...256).map { Row(name: "Folder-\($0)", value: .matchingFolder) }
    let preview = FolderSyncPreview(pairID: UUID(), revision: UUID(), rows: folders)
    do {
      _ = try await preview.matchingSubfolders(localRoots: [], remoteRoots: []) { _, _ in
        XCTFail("An oversized scan must stop before descending")
        throw CancellationError()
      }
      XCTFail("Expected a bounded scan")
    } catch FolderSyncReview.Failure.tooLarge {}
    let expired = FolderSyncPreview(
      pairID: UUID(), revision: UUID(), rows: [folders[0]], now: .now.advanced(by: .seconds(-181)))
    do {
      _ = try await expired.matchingSubfolders(localRoots: [], remoteRoots: []) { _, _ in
        XCTFail("Expired preview cannot read children")
        throw CancellationError()
      }
      XCTFail("Expected expiry")
    } catch FolderSyncPreview.Failure.stale {}
  }

  func testNestedComparisonBindsFolderAndRejectsUnsafeNamesAndReplay() async throws {
    let path = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    XCTAssertEqual(path.parent, FolderSyncPath())
    for name in ["..", "a/b", ".hidden", "secret.VaUlt", "a.icloud", "a\\b"] {
      XCTAssertThrowsError(
        try path.appending(name: name, localID: rootIdentity, remoteID: "different"))
    }
    XCTAssertThrowsError(
      try path.appending(name: "Cycle", localID: childIdentity, remoteID: "different"))
    XCTAssertThrowsError(
      try path.appending(name: "Cycle", localID: rootIdentity, remoteID: "album"))
    let rows = try FolderSyncReview.compare(
      local: .init(entries: [.init(name: "Album", value: .nonFile)], complete: true),
      remote: .init(entries: [.init(name: "Album", value: .nonFile)], complete: true), history: [])
    XCTAssertEqual(rows.first?.value, .matchingFolder)
    XCTAssertNil(FolderSyncPreview.copy(for: try XCTUnwrap(rows.first)))
    let id = UUID()
    let rev = UUID()
    let row = Row(name: "A", value: .suggestUpload(source: local, destination: nil))
    let old = FolderSyncPreview(pairID: id, revision: rev, rows: [row], path: path)
    let other = FolderSyncPreview(pairID: id, revision: rev, rows: [row])
    _ = try old.consume(row, pairID: id, revision: rev)
    XCTAssertThrowsError(try old.confirm(row, against: other))
    XCTAssertThrowsError(
      try other.consumeNextNewFile(
        [row][...], pairID: id, revision: rev, deadline: old.expires, path: path))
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

  func testAutomaticDownloadsRequireCurrentAccountAndRevisionAndCanBeDisabled() async throws {
    let store = try fixture()
    let owner = account()
    let other = account()
    let selected = try pair(owner)
    let unrelated = try pair(other, local: [siblingIdentity, root, sibling])
    try store.addSyncPair(selected, for: owner)
    try store.addSyncPair(unrelated, for: other)
    let legacy = try store.syncPairs(for: owner)
    let revision = try XCTUnwrap(legacy.revision)
    let otherRevision = try XCTUnwrap(store.syncPairs(for: other).revision)
    let saved = try XCTUnwrap(legacy.pairs.first)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved))
    XCTAssertNil((encoded as? [String: Any])?["automaticDownloads"])
    XCTAssertNil(saved.automaticDownloads)

    XCTAssertThrowsError(
      try store.setAutomaticDownloads(
        true, pairID: selected.id, for: other, revision: otherRevision))
    XCTAssertThrowsError(
      try store.setAutomaticDownloads(
        true, pairID: selected.id, for: owner, revision: UUID()))
    let enabled = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: revision)
    XCTAssertNotEqual(enabled, revision)
    XCTAssertEqual(try store.syncPairs(for: owner).pairs.first?.automaticDownloads, true)
    XCTAssertThrowsError(
      try store.setAutomaticDownloads(
        false, pairID: selected.id, for: owner, revision: revision))
    let disabled = try store.setAutomaticDownloads(
      false, pairID: selected.id, for: owner, revision: enabled)
    let reopened = try store.syncPairs(for: owner)
    XCTAssertEqual(reopened.revision, disabled)
    XCTAssertNotEqual(disabled, enabled)
    XCTAssertEqual(reopened.pairs.first?.automaticDownloads, false)
    XCTAssertNil(reopened.pairs.first?.lastVerifiedCopy)
    XCTAssertEqual(try store.syncPairs(for: other).revision, otherRevision)
    XCTAssertNil(try store.syncPairs(for: other).pairs.first?.automaticDownloads)
  }

  func testBackgroundAccessIsSeparateVersionedAndRevokedWithAutomation() async throws {
    let store = try fixture()
    let owner = account()
    let selected = try pair(owner)
    try store.addSyncPair(selected, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let first = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: initial)
    XCTAssertNil(try store.syncPairs(for: owner).pairs.first?.backgroundConsent)
    let off = try store.setAutomaticDownloads(
      false, pairID: selected.id, for: owner, revision: first)
    let second = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: off, requiresCharging: true,
      allowBackground: true)
    let saved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let consent = try XCTUnwrap(saved.backgroundConsent)
    XCTAssertTrue(saved.requiresCharging)
    XCTAssertFalse(saved.syncsEdits)
    let record = try store.path(for: owner.id, create: false).deletingPathExtension()
      .appendingPathExtension("sync.json")
    let original = try Data(contentsOf: record)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
    XCTAssertEqual(object["version"] as? Int, 7)
    object["version"] = 3
    try JSONSerialization.data(withJSONObject: object).write(to: record, options: .atomic)
    XCTAssertThrowsError(try store.syncPairs(for: owner))
    try original.write(to: record, options: .atomic)
    let disabled = try store.setAutomaticDownloads(
      false, pairID: selected.id, for: owner, revision: second)
    XCTAssertNil(try store.syncPairs(for: owner).pairs.first?.backgroundConsent)
    _ = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: disabled, allowBackground: true)
    XCTAssertNotEqual(
      try XCTUnwrap(store.syncPairs(for: owner).pairs.first?.backgroundConsent), consent)
  }

  func testChargingConsentPersistsAndIsClearedWhenDownloadsAreDisabled() async throws {
    let store = try fixture()
    let owner = account()
    let selected = try pair(owner)
    try store.addSyncPair(selected, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let enabled = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: initial, requiresCharging: true)
    let saved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(saved.requiresCharging)
    let encoded = try JSONEncoder().encode(saved)
    XCTAssertTrue(try JSONDecoder().decode(FolderSyncPair.self, from: encoded).requiresCharging)

    let disabled = try store.setAutomaticDownloads(
      false, pairID: selected.id, for: owner, revision: enabled, requiresCharging: true)
    XCTAssertFalse(try XCTUnwrap(store.syncPairs(for: owner).pairs.first).requiresCharging)
    _ = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: disabled)
    XCTAssertFalse(try XCTUnwrap(store.syncPairs(for: owner).pairs.first).requiresCharging)
  }

  func testChargingOnlyScheduleCannotBeReopenedAsUnrestrictedByOlderReaders() async throws {
    let store = try fixture()
    let owner = account()
    let selected = try pair(owner)
    try store.addSyncPair(selected, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    _ = try store.setAutomaticDownloads(
      true, pairID: selected.id, for: owner, revision: initial, requiresCharging: true)
    let record = try store.path(for: owner.id, create: false).deletingPathExtension()
      .appendingPathExtension("sync.json")
    var saved = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
    XCTAssertEqual(saved["version"] as? Int, 3)
    saved["version"] = 1
    try JSONSerialization.data(withJSONObject: saved).write(to: record, options: .atomic)
    XCTAssertThrowsError(try store.syncPairs(for: owner))
  }

  func testEditUploadRequiresTwoIdenticalObservationsUnderCurrentConsent() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let downloadRevision = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: initial)
    let downloadOnly = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let enabled = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: downloadRevision, syncEdits: true)
    let active = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertFalse(downloadOnly.syncsEdits)
    XCTAssertTrue(active.syncsEdits)
    let currentRemote = Decision.Remote(resourceID: remote.resourceID, etag: remote.etag, size: 6)!
    let old = Decision.Baseline(local: local, remote: currentRemote)
    func edit(
      _ name: String = "file", identity: UInt8 = 1, size: Int64 = 3,
      digest: String = "b", previous: Decision.Baseline? = nil
    ) -> Row {
      let current = Decision.Local(sha256: String(repeating: digest, count: 64), size: size)!
        .identified(by: Data([identity]))
      return Row(name: name, value: .offerLocalEdit(local: current, previous: previous ?? old))
    }
    let now = ContinuousClock.now
    let first = try FolderSyncAutomaticPlan(rows: [edit()], pair: active, previous: nil, now: now)
    XCTAssertTrue(first.waitingForStableEdit)
    XCTAssertFalse(first.needsReview)
    XCTAssertTrue(first.selected.isEmpty)
    let previous = try XCTUnwrap(first.editSamples)
    func plan(_ row: Row, after seconds: Int = 900, using pair: FolderSyncPair? = nil) throws
      -> FolderSyncAutomaticPlan
    {
      try FolderSyncAutomaticPlan(
        rows: [row], pair: pair ?? active, previous: previous,
        now: now.advanced(by: .seconds(seconds)))
    }
    for seconds in [0, 59, 86_401] {
      XCTAssertTrue(try plan(edit(), after: seconds).selected.isEmpty)
    }
    for seconds in [60, 900, 86_400] {
      XCTAssertEqual(try plan(edit(), after: seconds).selected.count, 1)
    }
    let change = Decision.Remote(resourceID: "file", etag: "\"new\"", size: 6)!
    for row in [
      edit("other"), edit(identity: 2), edit(size: 4), edit(digest: "c"),
      edit(previous: .init(local: local, remote: change)),
    ] {
      XCTAssertTrue(try plan(row).waitingForStableEdit)
      XCTAssertTrue(try plan(row).selected.isEmpty)
    }
    XCTAssertTrue(try plan(edit(size: 0)).needsReview)
    XCTAssertTrue(try plan(edit(), using: downloadOnly).selected.isEmpty)
    let stable = try plan(edit())
    let replaced = FolderSyncPreview(
      pairID: active.id, revision: enabled, rows: [edit(identity: 2)])
    XCTAssertThrowsError(try stable.consume(at: 0, from: replaced, pair: active, revision: enabled))
    let disabled = try store.setAutomaticDownloads(
      false, pairID: saved.id, for: owner, revision: enabled)
    _ = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner,
      revision: disabled, syncEdits: true)
    let renewed = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(try plan(edit(), using: renewed).waitingForStableEdit)
  }

  func testEditBudgetIncludesVerifiedPriorVersionAndBindsItsSize() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let recorded = try store.recordSync(
      saved.id, name: "notes", verified: .init(local: local, remote: remote),
      for: owner, revision: initial)
    let revision = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: recorded, syncEdits: true)
    let active = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let edited = Decision.Local(sha256: String(repeating: "b", count: 64), size: 1)!
      .identified(by: Data([2]))
    func edits(_ size: Int64?) throws -> [Row] {
      let current = Decision.Remote(resourceID: remote.resourceID, etag: remote.etag, size: size)!
      return try active.compare(
        local: .init(entries: [.init(name: "notes", value: .file(edited))], complete: true),
        remote: .init(entries: [.init(name: "notes", value: .file(current))], complete: true),
        offerLocalEdits: true, automatic: true)
    }
    let limit: Int64 = 128 * 1_024 * 1_024
    let now = ContinuousClock.now
    let first = try FolderSyncAutomaticPlan(
      rows: edits(limit + 1), pair: active, previous: nil, now: now)
    let samples = try XCTUnwrap(first.editSamples)
    let later = now.advanced(by: .seconds(60))
    let another = Decision.Remote(resourceID: "other", etag: "\"v\"", size: 1)!
    let second = try FolderSyncAutomaticPlan(
      rows: edits(limit + 1) + [
        Row(name: "small", value: .suggestDownload(source: another, preserving: nil))
      ], pair: active, previous: samples, now: later)
    XCTAssertEqual(second.selected.map(\.name), ["notes"])
    XCTAssertTrue(second.hasMore)
    XCTAssertFalse(second.needsReview)
    let changed = try edits(1)
    let changing = try FolderSyncAutomaticPlan(
      rows: changed, pair: active, previous: samples, now: later)
    XCTAssertTrue(changing.waitingForStableEdit)
    let fresh = FolderSyncPreview(pairID: active.id, revision: revision, rows: changed)
    XCTAssertThrowsError(try second.consume(at: 0, from: fresh, pair: active, revision: revision))
    let unknown = try FolderSyncAutomaticPlan(
      rows: edits(nil), pair: active, previous: samples, now: later)
    XCTAssertTrue(unknown.needsReview)
    XCTAssertTrue(unknown.selected.isEmpty)
  }

  func testAutomaticCloudEditsRequireVerifiedUnchangedOriginalAndNewConsent() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let recorded = try store.recordSync(
      saved.id, name: "notes.txt",
      verified: .init(local: local, remote: remote), for: owner, revision: initial)
    let legacy = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: recorded)
    let downloadOnly = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let activeRevision = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner,
      revision: legacy, syncEdits: true)
    let active = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    func compare(
      _ name: String = "notes.txt", digest: String = "a", device: UInt8 = 1,
      resource: String = "file"
    ) throws -> [Row] {
      let deviceFile = Decision.Local(sha256: String(repeating: digest, count: 64), size: 5)!
        .identified(by: Data([device]))
      let changed = Decision.Remote(resourceID: resource, etag: "\"updated\"", size: 6)!
      return try active.compare(
        local: .init(entries: [.init(name: name, value: .file(deviceFile))], complete: true),
        remote: .init(entries: [.init(name: name, value: .file(changed))], complete: true),
        offerLocalEdits: true, automatic: true)
    }
    let rows = try compare()
    let plan = try FolderSyncAutomaticPlan(rows: rows, pair: active, previous: nil)
    XCTAssertEqual(plan.selected.count, 1)
    XCTAssertTrue(plan.needsReview)
    let fresh = FolderSyncPreview(pairID: saved.id, revision: activeRevision, rows: rows)
    guard
      case .saveServerCopy(let copy) = try plan.consume(
        at: 0, from: fresh, pair: active, revision: activeRevision)
    else { return XCTFail("Expected a separate server copy") }
    XCTAssertNotEqual(copy.destinationName, "notes.txt")
    let swapped = FolderSyncPreview(
      pairID: saved.id, revision: activeRevision,
      rows: try compare(device: 2))
    XCTAssertThrowsError(
      try plan.consume(at: 0, from: swapped, pair: active, revision: activeRevision))
    XCTAssertTrue(
      try FolderSyncAutomaticPlan(rows: rows, pair: downloadOnly, previous: nil).selected.isEmpty)
    for unsafe in try [compare(digest: "c"), compare("other.txt"), compare(resource: "replaced")] {
      let excluded = try FolderSyncAutomaticPlan(rows: unsafe, pair: active, previous: nil)
      XCTAssertTrue(excluded.needsReview)
      XCTAssertTrue(excluded.selected.isEmpty)
    }

    let pending = try store.beginAutomaticServerCopy(
      saved.id, name: "notes.txt", copy: copy, for: owner, revision: activeRevision)
    let interrupted = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(
      try FolderSyncAutomaticPlan(rows: rows, pair: interrupted, previous: nil).selected.isEmpty)
    XCTAssertThrowsError(
      try store.beginAutomaticServerCopy(
        saved.id, name: "notes.txt", copy: copy, for: owner, revision: pending))
    let disabled = try store.setAutomaticDownloads(
      false, pairID: saved.id, for: owner, revision: pending)
    let record = try store.path(for: owner.id, create: false).deletingPathExtension()
      .appendingPathExtension("sync.json")
    let bytes = try Data(contentsOf: record)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    XCTAssertEqual(object["version"] as? Int, 4)
    object["version"] = 1
    try JSONSerialization.data(withJSONObject: object).write(to: record, options: .atomic)
    XCTAssertThrowsError(try store.syncPairs(for: owner))
    try bytes.write(to: record, options: .atomic)
    _ = try store.recordServerCopy(
      saved.id, name: "notes.txt",
      verified: .init(
        local: Decision.Local(sha256: String(repeating: "d", count: 64))!, remote: copy.remote),
      for: owner, revision: disabled)
    let completed = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
    XCTAssertEqual(completed["version"] as? Int, 1)
  }

  func testUnverifiedAutomaticEditSurvivesReopenUntilManualReconciliation() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let original = Decision.Baseline(local: local, remote: remote)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let confirmed = try store.recordSync(
      saved.id, name: "A", verified: original,
      for: owner, revision: initial)
    XCTAssertThrowsError(
      try store.beginAutomaticEdit(
        saved.id, name: "A", previous: original,
        for: owner, revision: confirmed))
    let enabled = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner,
      revision: confirmed, syncEdits: true)
    let pending = try store.beginAutomaticEdit(
      saved.id, name: "A", previous: original,
      for: owner, revision: enabled)
    XCTAssertThrowsError(
      try store.beginAutomaticEdit(
        saved.id, name: "A", previous: original,
        for: owner, revision: pending))
    let reopened = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let edited = Decision.Local(sha256: String(repeating: "c", count: 64), size: 3)!
    func comparison(_ pair: FolderSyncPair, bytes: Decision.Local, automatic: Bool) throws -> Row {
      try XCTUnwrap(
        pair.compare(
          local: .init(entries: [.init(name: "A", value: .file(bytes))], complete: true),
          remote: .init(entries: [.init(name: "A", value: .file(remote))], complete: true),
          offerLocalEdits: true, automatic: automatic
        ).first)
    }
    XCTAssertEqual(
      try comparison(reopened, bytes: edited, automatic: true).value, .awaitingVerification)
    XCTAssertEqual(
      try comparison(reopened, bytes: edited, automatic: false).value,
      .offerLocalEdit(local: edited, previous: original))
    let restored = try comparison(reopened, bytes: local, automatic: false)
    XCTAssertEqual(restored.match, original)
    _ = try store.recordSyncMatches(
      saved.id, matches: [.init(name: "A", value: original)],
      for: owner, revision: pending)
    let resolved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertEqual(try comparison(resolved, bytes: local, automatic: true).value, .unchanged)
  }

  func testMatchingSubfolderAutomationRequiresSeparateConsentAndSharesPairBudget() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let basic = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: initial)
    let rootOnly = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let path = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    func tree(_ revision: UUID) -> [FolderSyncPreview] {
      let top = FolderSyncPreview(
        pairID: saved.id, revision: revision,
        rows: [.init(name: "Album", value: .matchingFolder)]
          + (0..<31).map { index in
            let item = Decision.Remote(resourceID: "root-\(index)", etag: "\"etag\"", size: 1)!
            return Row(name: "\(index).txt", value: .suggestDownload(source: item, preserving: nil))
          })
      let child = FolderSyncPreview(
        pairID: saved.id, revision: revision,
        rows: (0..<2).map { index in
          let item = Decision.Remote(resourceID: "child-\(index)", etag: "\"etag\"", size: 1)!
          return Row(name: "\(index).txt", value: .suggestDownload(source: item, preserving: nil))
        }, path: path)
      return [top, child]
    }
    XCTAssertFalse(rootOnly.includesMatchingSubfolders)
    XCTAssertThrowsError(
      try FolderSyncAutomaticPlan(tree: tree(basic), pair: rootOnly, previous: nil))
    let rev = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: basic,
      includeMatchingSubfolders: true)
    let enabled = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(enabled.includesMatchingSubfolders)
    let previews = tree(rev)
    let plan = try FolderSyncAutomaticPlan(tree: previews, pair: enabled, previous: nil)
    XCTAssertEqual(plan.actions.count, 32)
    XCTAssertEqual(plan.actions.last?.path, path)
    XCTAssertTrue(plan.hasMore)
    XCTAssertFalse(plan.needsReview)
    let replaced = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "different")
    let other = FolderSyncPreview(
      pairID: saved.id, revision: rev, rows: previews[1].rows, path: replaced)
    XCTAssertThrowsError(try plan.consume(at: 31, from: other, pair: enabled, revision: rev))
    XCTAssertThrowsError(try plan.consume(at: 31, from: previews[1], pair: rootOnly, revision: rev))
    XCTAssertNotNil(try plan.consume(at: 31, from: previews[1], pair: enabled, revision: rev))
  }

  func testDeviceFolderPlannerDefersUntilAfterCopiesAndRejectsOverflow() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let recursive = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: revision, includeMatchingSubfolders: true)
    let original = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let folders = (0..<256).map { Row(name: "Folder-\($0)", value: .missingOnDevice) }
    let previous = try FolderSyncAutomaticPlan(rows: folders, pair: original, previous: nil)
    XCTAssertTrue(previous.deviceFolders.isEmpty)
    XCTAssertTrue(previous.needsReview)
    let disabled = try store.setAutomaticDownloads(
      false, pairID: saved.id, for: owner, revision: recursive)
    _ = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: disabled, includeMatchingSubfolders: true,
      createDeviceFolders: true)
    let active = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    func plan(_ rows: [Row]) throws -> FolderSyncAutomaticPlan {
      try FolderSyncAutomaticPlan(rows: rows, pair: active, previous: nil)
    }
    let remote = try XCTUnwrap(Decision.Remote(resourceID: "file", etag: "\"v\"", size: 1))
    let download = Row(name: "one.txt", value: .suggestDownload(source: remote, preserving: nil))
    let first = try plan(folders + [download])
    XCTAssertEqual(first.actions.count, 1)
    XCTAssertTrue(first.deviceFolders.isEmpty)
    XCTAssertTrue(first.hasMore)
    let second = try plan(folders + [Row(name: "Local", value: .missingInCloud)])
    XCTAssertEqual(second.deviceFolders.map(\.row.name), folders.map(\.name))
    XCTAssertTrue(second.needsReview)
    XCTAssertTrue(second.actions.isEmpty)
    XCTAssertThrowsError(try plan(folders + [Row(name: "More", value: .missingOnDevice)])) {
      XCTAssertEqual($0 as? FolderSyncReview.Failure, .tooLarge)
    }
  }

  func testDeviceFolderCreationRequiresFreshConsentAndCurrentReader() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    XCTAssertThrowsError(
      try store.setAutomaticDownloads(
        true, pairID: saved.id, for: owner, revision: initial, createDeviceFolders: true))
    let matching = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: initial, includeMatchingSubfolders: true)
    let legacy = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(legacy.includesMatchingSubfolders)
    XCTAssertFalse(legacy.createsDeviceFolders)
    XCTAssertThrowsError(
      try store.setAutomaticDownloads(
        true, pairID: saved.id, for: owner, revision: matching, includeMatchingSubfolders: true,
        createDeviceFolders: true))
    let disabled = try store.setAutomaticDownloads(
      false, pairID: saved.id, for: owner, revision: matching)
    _ = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: disabled, includeMatchingSubfolders: true,
      createDeviceFolders: true)
    let enabled = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(enabled.createsDeviceFolders)
    XCTAssertFalse(enabled.syncsEdits)
    let record = try store.path(for: owner.id, create: false).deletingPathExtension()
      .appendingPathExtension("sync.json")
    var json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
    XCTAssertEqual(json["version"] as? Int, 6)
    json["version"] = 5
    try JSONSerialization.data(withJSONObject: json).write(to: record, options: .atomic)
    XCTAssertThrowsError(try store.syncPairs(for: owner))
    var invalid = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(enabled)) as? [String: Any])
    invalid.removeValue(forKey: "automaticMatchingSubfolders")
    let malformed = try JSONDecoder().decode(
      FolderSyncPair.self, from: JSONSerialization.data(withJSONObject: invalid))
    XCTAssertThrowsError(try malformed.validate(account: owner))
  }

  func testDeviceFolderFinishBindsExactPendingParentNameAndIDAndRecordsHistory() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let enabled = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: initial, requiresCharging: true,
      syncEdits: true, includeMatchingSubfolders: true, createDeviceFolders: true)
    let parent = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    let row = Row(name: "Trip", value: .missingOnDevice)
    let wrongSide = Row(name: "Local", value: .missingInCloud)
    let preview = FolderSyncPreview(
      pairID: saved.id, revision: enabled, rows: [row, wrongSide], path: parent)
    let proposal = try preview.proposal(for: row, source: .cloud(Data("trip".utf8)))
    for invalid in [
      try preview.proposal(for: row, source: .cloud(Data("album".utf8))),
      try preview.proposal(for: wrongSide, source: .device(siblingIdentity)),
    ] {
      XCTAssertThrowsError(
        try store.beginAutomaticDeviceFolder(
          saved.id, proposal: invalid, parent: parent, for: owner, revision: enabled))
    }
    let pending = try store.beginAutomaticDeviceFolder(
      saved.id, proposal: proposal, parent: parent, for: owner, revision: enabled)
    let path = try parent.appending(name: "Trip", localID: siblingIdentity, remoteID: "trip")
    XCTAssertThrowsError(
      try store.finishAutomaticDeviceFolder(
        saved.id, path: path, for: owner, revision: enabled))
    for wrong in [
      parent.parent,
      try parent.appending(name: "trip", localID: siblingIdentity, remoteID: "trip"),
      try parent.appending(name: "Trip", localID: siblingIdentity, remoteID: "other"),
      try FolderSyncPath().appending(name: "Trip", localID: siblingIdentity, remoteID: "trip"),
    ] {
      XCTAssertThrowsError(
        try store.finishAutomaticDeviceFolder(
          saved.id, path: wrong, for: owner, revision: pending))
    }
    XCTAssertEqual(try store.syncPairs(for: owner).pairs.first?.hasPendingDeviceFolder, true)
    let completed = try store.finishAutomaticDeviceFolder(
      saved.id, path: path, for: owner, revision: pending)
    let after = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertFalse(after.hasPendingDeviceFolder)
    XCTAssertTrue(after.createsDeviceFolders)
    XCTAssertTrue(after.requiresCharging)
    XCTAssertTrue(after.syncsEdits)
    XCTAssertNil(after.lastVerifiedCopy)
    let rows = try after.compare(
      local: .init(entries: [], complete: true),
      remote: .init(entries: [.init(name: "Trip", value: .nonFile)], complete: true),
      path: parent, automatic: true)
    XCTAssertEqual(rows.map(\.value), [.conflict(.occupied)])
    XCTAssertThrowsError(
      try store.finishAutomaticDeviceFolder(
        saved.id, path: path, for: owner, revision: completed))
    XCTAssertThrowsError(
      try store.beginAutomaticDeviceFolder(
        saved.id, proposal: proposal, parent: parent, for: owner, revision: completed))
  }

  func testInterruptedDeviceFolderRequiresDisableAndNewReviewBeforeResuming() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let baseline = Decision.Baseline(local: local, remote: remote)
    let history = try store.recordSync(
      saved.id, name: "kept", verified: baseline, for: owner, revision: initial)
    let enabled = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: history, includeMatchingSubfolders: true,
      createDeviceFolders: true)
    let row = Row(name: "Album", value: .missingOnDevice)
    let preview = FolderSyncPreview(pairID: saved.id, revision: enabled, rows: [row])
    let proposal = try preview.proposal(for: row, source: .cloud(Data("album".utf8)))
    let pending = try store.beginAutomaticDeviceFolder(
      saved.id, proposal: proposal, parent: .init(), for: owner, revision: enabled)
    let reopened = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(reopened.hasPendingDeviceFolder)
    XCTAssertThrowsError(
      try store.beginAutomaticDeviceFolder(
        saved.id, proposal: proposal, parent: .init(), for: owner, revision: pending))
    XCTAssertThrowsError(
      try store.setAutomaticDownloads(
        true, pairID: saved.id, for: owner, revision: pending, includeMatchingSubfolders: true))
    let path = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    XCTAssertThrowsError(
      try store.recordCreatedSyncFolder(saved.id, path: path, for: owner, revision: pending))
    let disabled = try store.setAutomaticDownloads(
      false, pairID: saved.id, for: owner, revision: pending)
    let paused = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertFalse(paused.hasPendingDeviceFolder)
    XCTAssertFalse(paused.createsDeviceFolders)
    XCTAssertFalse(paused.includesMatchingSubfolders)
    XCTAssertThrowsError(
      try store.finishAutomaticDeviceFolder(saved.id, path: path, for: owner, revision: pending))
    let resumed = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: disabled, includeMatchingSubfolders: true)
    XCTAssertThrowsError(
      try store.beginAutomaticDeviceFolder(
        saved.id, proposal: proposal, parent: .init(), for: owner, revision: resumed))
    let after = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let rows = try after.compare(
      local: .init(entries: [.init(name: "kept", value: .file(local))], complete: true),
      remote: .init(entries: [.init(name: "kept", value: .file(remote))], complete: true))
    XCTAssertEqual(rows.map(\.value), [.unchanged])
  }

  func testNestedEditSamplesBindFolderAndUncertainWritesStayInTheirBranch() async throws {
    let store = try fixture()
    let owner = account()
    let saved = try pair(owner)
    try store.addSyncPair(saved, for: owner)
    let initial = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let first = try FolderSyncPath().appending(
      name: "Album", localID: childIdentity, remoteID: "album")
    let second = try FolderSyncPath().appending(
      name: "Trip", localID: siblingIdentity, remoteID: "trip")
    let baseline = Decision.Baseline(
      local: local,
      remote: Decision.Remote(resourceID: remote.resourceID, etag: remote.etag, size: 1)!)
    let recorded = try store.recordSync(
      saved.id, name: "notes.txt", verified: baseline,
      for: owner, revision: initial, path: first)
    let rev = try store.setAutomaticDownloads(
      true, pairID: saved.id, for: owner, revision: recorded,
      syncEdits: true, includeMatchingSubfolders: true)
    let enabled = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let bytes = Decision.Local(sha256: String(repeating: "e", count: 64), size: 8)!.identified(
      by: Data([5]))
    let edit = Row(name: "notes.txt", value: .offerLocalEdit(local: bytes, previous: baseline))
    func tree(in path: FolderSyncPath) -> [FolderSyncPreview] {
      [
        FolderSyncPreview(pairID: saved.id, revision: rev, rows: []),
        FolderSyncPreview(pairID: saved.id, revision: rev, rows: [edit], path: path),
      ]
    }
    let now = ContinuousClock.now
    let observed = try FolderSyncAutomaticPlan(
      tree: tree(in: first), pair: enabled, previous: nil, now: now)
    let later = now.advanced(by: .seconds(900))
    let other = try FolderSyncAutomaticPlan(
      tree: tree(in: second), pair: enabled,
      previous: observed.editSamples, now: later)
    XCTAssertTrue(other.waitingForStableEdit)
    XCTAssertTrue(other.selected.isEmpty)
    let stable = try FolderSyncAutomaticPlan(
      tree: tree(in: first), pair: enabled,
      previous: observed.editSamples, now: later)
    XCTAssertEqual(stable.actions.count, 1)
    let unknown = try store.beginAutomaticEdit(
      saved.id, name: "notes.txt", previous: baseline,
      for: owner, revision: rev, path: first)
    let paused = try store.setAutomaticDownloads(
      false, pairID: saved.id, for: owner, revision: unknown)
    let pending = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertFalse(pending.includesMatchingSubfolders)
    let device = FolderSyncReview.Inventory<Decision.Local>(
      entries: [.init(name: "notes.txt", value: .file(bytes))], complete: true)
    let cloud = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [.init(name: "notes.txt", value: .file(remote))], complete: true)
    XCTAssertEqual(
      try pending.compare(local: device, remote: cloud, path: first, automatic: true).first?.value,
      .awaitingVerification)
    XCTAssertNotEqual(
      try pending.compare(local: device, remote: cloud, path: second, automatic: true).first?.value,
      .awaitingVerification)
    let record = try store.path(for: owner.id, create: false).deletingPathExtension()
      .appendingPathExtension("sync.json")
    let data = try Data(contentsOf: record)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(object["version"] as? Int, 5)
    object["version"] = 4
    try JSONSerialization.data(withJSONObject: object).write(to: record, options: .atomic)
    XCTAssertThrowsError(try store.syncPairs(for: owner))
    try data.write(to: record, options: .atomic)
    _ = try store.recordLocalEdit(
      saved.id, name: "notes.txt", previous: baseline,
      verified: .init(local: bytes, remote: Decision.Remote(resourceID: "file", etag: "\"new\"")!),
      for: owner, revision: paused, path: first)
    let resolved = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
    XCTAssertEqual(resolved["version"] as? Int, 2)
  }

  func testLegacyAutomaticDownloadsDoNotAcquireChargingRestriction() async throws {
    let owner = account()
    let store = try fixture()
    let selected = try pair(owner)
    try store.addSyncPair(selected, for: owner)
    let revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    _ = try store.setAutomaticDownloads(true, pairID: selected.id, for: owner, revision: revision)
    let saved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    var legacy = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
    legacy.removeValue(forKey: "automaticDownloadsRequireCharging")
    let decoded = try JSONDecoder().decode(
      FolderSyncPair.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertEqual(decoded.automaticDownloads, true)
    XCTAssertFalse(decoded.requiresCharging)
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

  func testMatchingMoreThanEightFilesRequiresTheExactSelectedPage() async throws {
    let id = UUID()
    let revision = UUID()
    let names = (0..<10).map { "file-\($0)" }
    let rows = try FolderSyncReview.compare(
      local: .init(entries: names.map { .init(name: $0, value: .file(local)) }, complete: true),
      remote: .init(entries: names.map { .init(name: $0, value: .file(remote)) }, complete: true),
      history: [], offerServerCopies: true)
    let preview = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    XCTAssertEqual(preview.matchPageCount, 2)
    XCTAssertEqual(preview.matchPage(0).count, 8)
    XCTAssertTrue(preview.matchPage(-1).isEmpty)
    XCTAssertTrue(preview.matchPage(Int.max).isEmpty)
    let selected = try preview.consumeMatchCandidates(pairID: id, revision: revision, page: 1)
    XCTAssertEqual(selected.map(\.name), ["file-8", "file-9"])
    let fresh = FolderSyncPreview(pairID: id, revision: revision, rows: rows)
    try fresh.requireMatchesCurrent(
      selected, pairID: id, revision: revision, deadline: preview.expires, page: 1)
    XCTAssertThrowsError(
      try fresh.requireMatchesCurrent(
        selected, pairID: id, revision: revision, deadline: preview.expires))
    XCTAssertThrowsError(try preview.consumeMatchCandidates(pairID: id, revision: revision))
  }

  func testMatchReviewRequiresTheSameVersionsAndCannotBeReplayedAsACopy() async throws {
    let name = "duplicate.txt"
    let pairID = UUID()
    let revision = UUID()
    func make(_ version: Decision.Remote) throws -> FolderSyncPreview {
      let rows = try FolderSyncReview.compare(
        local: .init(entries: [.init(name: name, value: .file(local))], complete: true),
        remote: .init(entries: [.init(name: name, value: .file(version))], complete: true),
        history: [], offerServerCopies: true)
      return FolderSyncPreview(pairID: pairID, revision: revision, rows: rows)
    }
    let preview = try make(remote)
    let selected = try preview.consumeMatchCandidates(pairID: pairID, revision: revision)
    XCTAssertEqual(selected.map(\.name), [name])
    let row = try XCTUnwrap(selected.first)
    XCTAssertThrowsError(try preview.consume(row, pairID: pairID, revision: revision))
    let fresh = try make(remote)
    try fresh.requireMatchesCurrent(
      selected, pairID: pairID, revision: revision, deadline: preview.expires)
    let resized = try XCTUnwrap(
      Decision.Remote(resourceID: remote.resourceID, etag: remote.etag, size: 0))
    XCTAssertThrowsError(
      try make(resized).requireMatchesCurrent(
        selected, pairID: pairID, revision: revision, deadline: preview.expires))
    let changed = try XCTUnwrap(Decision.Remote(resourceID: remote.resourceID, etag: "\"new\""))
    XCTAssertThrowsError(
      try make(changed).requireMatchesCurrent(
        selected, pairID: pairID, revision: revision, deadline: preview.expires))
    XCTAssertThrowsError(
      try fresh.requireMatchesCurrent(
        selected, pairID: pairID, revision: revision, deadline: preview.expires,
        now: preview.expires))
  }

  func testMatchedGroupSavesNewAndReconciledBaselinesAndClearsSiblingEvidence() async throws {
    let store = try fixture()
    let owner = account()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let baseline = Decision.Baseline(local: local, remote: remote)
    let original = try store.recordSync(
      p.id, name: "A", verified: baseline, for: owner, revision: revision)
    let sibling = try store.recordServerCopy(
      p.id, name: "A", verified: baseline, for: owner, revision: original)
    let lastCopy = try XCTUnwrap(store.syncPairs(for: owner).pairs.first?.lastVerifiedCopy)
    let updatedLocal = try XCTUnwrap(Decision.Local(sha256: String(repeating: "b", count: 64)))
    let updatedRemote = try XCTUnwrap(
      Decision.Remote(resourceID: remote.resourceID, etag: "\"new\""))
    let updated = Decision.Baseline(local: updatedLocal, remote: updatedRemote)
    let saved = try store.recordSyncMatches(
      p.id, matches: [.init(name: "A", value: updated), .init(name: "B", value: baseline)],
      for: owner, revision: sibling)
    let reopened = try store.syncPairs(for: owner)
    XCTAssertEqual(reopened.revision, saved)
    XCTAssertNotEqual(saved, sibling)
    let pair = try XCTUnwrap(reopened.pairs.first)
    XCTAssertEqual(pair.lastVerifiedCopy, lastCopy)
    let phone = FolderSyncReview.Inventory<Decision.Local>(
      entries: [
        .init(name: "A", value: .file(updatedLocal)), .init(name: "B", value: .file(local)),
      ],
      complete: true)
    let server = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [
        .init(name: "A", value: .file(updatedRemote)), .init(name: "B", value: .file(remote)),
      ],
      complete: true)
    XCTAssertEqual(
      try pair.compare(local: phone, remote: server).map(\.value), [.unchanged, .unchanged])
    let edited = FolderSyncReview.Inventory<Decision.Local>(
      entries: [.init(name: "A", value: .file(local)), .init(name: "B", value: .file(local))],
      complete: true)
    XCTAssertEqual(
      try pair.compare(local: edited, remote: server, offerLocalEdits: true).first?.value,
      .offerLocalEdit(local: local, previous: updated))
  }

  func testMatchingOriginalsDoesNotDependOnAVacantServerCopyName() throws {
    let name = "duplicate.txt"
    let sibling = try XCTUnwrap(FolderSyncReview.serverCopyName(for: name, remote: remote))
    let baseline = Decision.Baseline(local: local, remote: remote)
    let differentLocal = try XCTUnwrap(Decision.Local(sha256: String(repeating: "b", count: 64)))
    let pairID = UUID()
    let revision = UUID()
    func preview(
      _ originals: Decision.Local, siblingVersion: Decision.Local,
      history: [FolderSyncReview.Entry<FolderSyncReview.History>] = [],
      copies: [FolderSyncReview.Entry<Decision.Baseline>] = [],
      extra: [FolderSyncReview.Entry<Decision.Observation<Decision.Local>>] = []
    ) throws -> FolderSyncPreview {
      let rows = try FolderSyncReview.compare(
        local: .init(
          entries: [
            .init(name: name, value: .file(originals)),
            .init(name: sibling, value: .file(siblingVersion)),
          ] + extra, complete: true),
        remote: .init(entries: [.init(name: name, value: .file(remote))], complete: true),
        history: history, offerServerCopies: true, serverCopies: copies)
      return .init(pairID: pairID, revision: revision, rows: rows)
    }
    let occupied = try preview(local, siblingVersion: differentLocal)
    let selected = try occupied.consumeMatchCandidates(pairID: pairID, revision: revision)
    XCTAssertEqual(selected.map(\.name), [name])
    XCTAssertEqual(selected.first?.match, baseline)
    XCTAssertEqual(selected.first?.value, .conflict(.noCommonBaseline))
    XCTAssertNil(FolderSyncPreview.copy(for: try XCTUnwrap(selected.first)))

    let saved = try preview(
      local, siblingVersion: local, copies: [.init(name: name, value: baseline)])
    XCTAssertEqual(saved.matchCandidates.first?.value, .unchanged)
    try saved.requireMatchesCurrent(
      selected, pairID: pairID, revision: revision, deadline: occupied.expires)

    let interrupted = try preview(
      local, siblingVersion: local,
      history: [.init(name: name, value: .init(baseline: nil, pendingDownload: true))])
    XCTAssertTrue(interrupted.matchCandidates.isEmpty)
    let placeholder = try preview(
      local, siblingVersion: local, extra: [.init(name: ".\(name).icloud", value: .unverified)])
    XCTAssertTrue(placeholder.matchCandidates.isEmpty)
    let alias = try preview(
      local, siblingVersion: local, extra: [.init(name: name.uppercased(), value: .file(local))])
    XCTAssertTrue(alias.matchCandidates.isEmpty)
  }

  func testMatchedGroupRejectsStaleOrAliasedEvidenceWithoutPartialSave() async throws {
    let store = try fixture()
    let owner = account()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let baseline = Decision.Baseline(local: local, remote: remote)
    let pending = try store.recordSync(
      p.id, name: "Pending", verified: nil, for: owner, revision: revision)
    let placeholder = try store.recordSync(
      p.id, name: ".Cloud.icloud", verified: nil, for: owner, revision: pending)
    let original = try store.recordSync(
      p.id, name: "A", verified: baseline, for: owner, revision: placeholder)
    let saved = try store.recordServerCopy(
      p.id, name: "Sibling", verified: baseline, for: owner, revision: original)
    let changedLocal = try XCTUnwrap(Decision.Local(sha256: String(repeating: "b", count: 64)))
    let differentID = try XCTUnwrap(Decision.Remote(resourceID: "replacement", etag: remote.etag))
    typealias Match = FolderSyncReview.Entry<Decision.Baseline>
    let first = Match(name: "New", value: baseline)
    let invalid: [Match] = [
      .init(name: "new", value: baseline),
      .init(name: "a", value: baseline),
      .init(name: "Cloud", value: baseline),
      .init(name: "Pending", value: baseline),
      .init(name: "Raiun server copy-file", value: baseline),
      .init(name: "A", value: .init(local: local, remote: differentID)),
      .init(name: "A", value: .init(local: changedLocal, remote: remote)),
      .init(name: "Sibling", value: .init(local: changedLocal, remote: remote)),
      .init(name: "Sibling", value: .init(local: local, remote: differentID)),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let before = try encoder.encode(store.syncPairs(for: owner).pairs.first)
    for rejected in invalid {
      XCTAssertThrowsError(
        try store.recordSyncMatches(p.id, matches: [first, rejected], for: owner, revision: saved),
        rejected.name)
      XCTAssertEqual(try store.syncPairs(for: owner).revision, saved)
      XCTAssertEqual(try encoder.encode(store.syncPairs(for: owner).pairs.first), before)
    }
  }

  func testInterruptedDownloadAndSuccessfulReceiptSurviveReopening() async throws {
    let store = try fixture()
    let owner = account()
    let p = try pair(owner)
    try store.addSyncPair(p, for: owner)
    let first = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let pending = try store.recordSync(p.id, name: "A", verified: nil, for: owner, revision: first)
    let interrupted = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    XCTAssertTrue(interrupted.hasUnconfirmedOperation)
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
    XCTAssertFalse(saved.hasUnconfirmedOperation)
    XCTAssertEqual(try saved.compare(local: phone, remote: cloud).first?.value, .unchanged)
    XCTAssertEqual(
      try saved.compare(local: phone, remote: .init(entries: [], complete: true)).first?.value,
      .conflict(.previousCopyMissing))
    XCTAssertThrowsError(try store.forgetSyncPair(p.id, for: owner, revision: pending))
    try store.forgetSyncPair(p.id, for: owner, revision: final)
    XCTAssertTrue(try store.syncPairs(for: owner).pairs.isEmpty)
  }

  func testAutomaticComparisonLeavesInterruptedDownloadsForManualReview() async throws {
    let store = try fixture()
    let owner = account()
    let selected = try pair(owner)
    try store.addSyncPair(selected, for: owner)
    let revision = try XCTUnwrap(store.syncPairs(for: owner).revision)
    let pending = try store.recordSync(
      selected.id, name: "Interrupted", verified: nil, for: owner, revision: revision)
    _ = try store.setAutomaticDownloads(true, pairID: selected.id, for: owner, revision: pending)
    let saved = try XCTUnwrap(store.syncPairs(for: owner).pairs.first)
    let device = FolderSyncReview.Inventory<Decision.Local>(entries: [], complete: true)
    let newFile = try XCTUnwrap(Decision.Remote(resourceID: "new-file", etag: "\"tag\""))
    let cloud = FolderSyncReview.Inventory<Decision.Remote>(
      entries: [
        .init(name: "Interrupted", value: .file(remote)), .init(name: "New", value: .file(newFile)),
      ], complete: true)
    let manual = try saved.compare(local: device, remote: cloud)
    XCTAssertEqual(
      manual.map(\.value),
      [
        .suggestDownload(source: remote, preserving: nil),
        .suggestDownload(source: newFile, preserving: nil),
      ])
    let automatic = try saved.compare(local: device, remote: cloud, automatic: true)
    XCTAssertEqual(
      automatic.map(\.value),
      [
        .conflict(.interruptedDownload), .suggestDownload(source: newFile, preserving: nil),
      ])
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

  func testCloudRecoveryCopyKeepsOriginalBaselineAndBlocksReplayAfterRestart() async throws {
    let owner = account()
    let disk = try fixture()
    let pair = try pair(owner)
    try disk.addSyncPair(pair, for: owner)
    let path = try FolderSyncPath().appending(
      name: "Archive", localID: childIdentity, remoteID: "archive")
    let live = try XCTUnwrap(Decision.Local(sha256: local.sha256, size: 4))
      .identified(by: Data("device-file".utf8))
    let original = Decision.Baseline(local: live, remote: remote)
    let revision = try disk.recordSync(
      pair.id, name: "A.txt", verified: original, for: owner,
      revision: XCTUnwrap(disk.syncPairs(for: owner).revision), path: path)
    let stored = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    let phone = FolderSyncReview.Inventory(
      entries: [.init(name: "A.txt", value: .file(live))], complete: true)
    let absence = FolderSyncReview.Inventory<Decision.Remote>(entries: [], complete: true)
    let rows = try stored.compare(
      local: phone, remote: absence, path: path, offerCloudRecovery: true)
    let row = try XCTUnwrap(rows.first)
    let review = FolderSyncPreview(pairID: pair.id, revision: revision, rows: rows, path: path)
    XCTAssertTrue(review.newFiles.isEmpty)
    XCTAssertEqual(
      try review.consume(row, pairID: pair.id, revision: revision), .saveCloudRecoveryCopy(original)
    )
    XCTAssertThrowsError(try review.consume(row, pairID: pair.id, revision: revision))
    XCTAssertNil(
      try stored.compare(
        local: phone, remote: absence, path: path, automatic: true, offerCloudRecovery: true
      )
      .first.flatMap(FolderSyncPreview.copy(for:)))
    let replacement = live.identified(by: Data("replacement-file".utf8))
    let replaced = FolderSyncReview.Inventory(
      entries: [.init(name: "A.txt", value: .file(replacement))], complete: true)
    let freshRows = try stored.compare(
      local: replaced, remote: absence, path: path, offerCloudRecovery: true)
    let fresh = FolderSyncPreview(pairID: pair.id, revision: revision, rows: freshRows, path: path)
    XCTAssertThrowsError(try review.confirm(row, against: fresh))

    let destination = try FolderSyncReview.cloudRecoveryName(for: row.name)
    let reservation = UUID()
    try disk.reserveCloudRecoveryCopy(
      pair.id, name: row.name, baseline: original, destination: destination, for: owner,
      revision: revision, path: path, reservation: reservation)
    let reopened = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    XCTAssertEqual(
      try reopened.compare(local: phone, remote: absence, path: path, offerCloudRecovery: true)
        .first?.value, .cloudRecoveryCopyRecorded(name: destination, confirmed: false))
    XCTAssertThrowsError(
      try disk.reserveCloudRecoveryCopy(
        pair.id, name: row.name, baseline: original,
        destination: FolderSyncReview.cloudRecoveryName(for: row.name), for: owner,
        revision: reservation, path: path, reservation: UUID()))

    let created = try XCTUnwrap(Decision.Remote(resourceID: "recovered", etag: "\"copy\"", size: 4))
    _ = try disk.confirmCloudRecoveryCopy(
      pair.id, name: row.name, baseline: original, destination: destination, created: created,
      for: owner, reservation: reservation, path: path)
    let confirmed = try XCTUnwrap(disk.syncPairs(for: owner).pairs.first)
    XCTAssertEqual(try confirmed.verifiedOriginals(in: path)[Data("A.txt".utf8)], original)
    let cloud = FolderSyncReview.Inventory(
      entries: [.init(name: destination, value: .file(created))], complete: true)
    XCTAssertEqual(
      try confirmed.compare(local: phone, remote: cloud, path: path, offerCloudRecovery: true)
        .map(\.value), [.cloudRecoveryCopyRecorded(name: destination, confirmed: true)])
    XCTAssertEqual(
      try confirmed.compare(local: phone, remote: cloud, path: path, automatic: true)
        .map(\.value), [.conflict(.previousCopyMissing)])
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

  func testSingleReviewRejectsChangedProviderIdentityAndReportedLengths() throws {
    let pair = UUID()
    let revision = UUID()
    let now = ContinuousClock.now
    func make(_ row: Row, age: Int = 0) -> FolderSyncPreview {
      FolderSyncPreview(
        pairID: pair, revision: revision, rows: [row], now: now.advanced(by: .seconds(-age)))
    }
    let upload = newUpload("local", id: childIdentity, size: 4)
    let download = newDownload("cloud", id: "file", size: 4)
    let changed: [(Row, Row)] = [
      (upload, newUpload("local", id: siblingIdentity, size: 4)),
      (upload, newUpload("local", id: nil, size: 4)),
      (upload, newUpload("local", id: childIdentity, size: 5)),
      (download, newDownload("cloud", id: "file", size: 0)),
      (download, newDownload("cloud", id: "file", size: nil)),
    ]
    for (old, replacement) in changed {
      // Receipt equality deliberately excludes transient identity and size.
      XCTAssertEqual(old.value, replacement.value)
      XCTAssertThrowsError(try make(old).consume(replacement, pairID: pair, revision: revision))
      let original = make(old)
      _ = try original.consume(old, pairID: pair, revision: revision)
      XCTAssertThrowsError(try original.confirm(old, against: make(replacement)))
      XCTAssertThrowsError(try original.confirm(old, against: make(old)))
    }
    let checked = make(upload)
    _ = try checked.consume(upload, pairID: pair, revision: revision)
    XCTAssertThrowsError(try checked.confirm(upload, against: make(upload, age: 180)))
    let other = make(download)
    let reused = make(download)
    _ = try other.consume(download, pairID: pair, revision: revision)
    _ = try reused.consume(download, pairID: pair, revision: revision)
    XCTAssertThrowsError(try other.confirm(download, against: reused))
  }

  func testRestoreReviewsBindTheSurvivingFileObservation() throws {
    let history = FolderSyncReview.History(
      baseline: .init(local: local, remote: remote), pendingDownload: false)
    let device = try XCTUnwrap(Decision.Local(sha256: local.sha256, size: 12))
      .identified(by: childIdentity)
    let cloud = try XCTUnwrap(
      Decision.Remote(resourceID: remote.resourceID, etag: remote.etag, size: 12))
    let rows = try FolderSyncReview.compare(
      local: .init(entries: [.init(name: "device", value: .file(device))], complete: true),
      remote: .init(entries: [.init(name: "cloud", value: .file(cloud))], complete: true),
      history: ["cloud", "device"].map { .init(name: $0, value: history) },
      offerCloudRestore: true)
    guard rows.count == 2, case .offerDeviceRestore(let fromCloud) = rows[0].value,
      case .offerCloudRestore(let fromDevice) = rows[1].value
    else { return XCTFail("Expected both explicit restore choices") }
    XCTAssertEqual(fromCloud.remote.size, 12)
    XCTAssertEqual(fromDevice.local.size, 12)
    XCTAssertEqual(fromDevice.local.providerIdentity, childIdentity)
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
