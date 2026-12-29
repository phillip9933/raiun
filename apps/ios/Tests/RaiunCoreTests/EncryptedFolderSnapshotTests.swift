import CryptoKit
import Foundation
import Synchronization
import XCTest

@testable import RaiunCore

@MainActor
final class EncryptedFolderSnapshotTests: XCTestCase {
  private typealias Snapshot = EncryptedFolderSnapshot
  private let account = EncryptedSpaceFixtures.account
  private let epoch = UUID()
  private let proofBytes = Data("synthetic proof".utf8)
  private let ciphertext = Data(
    base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")!
  private let key = SymmetricKey(data: Data(repeating: 0x23, count: 32))
  private final class Members: Sendable {
    let storage = Mutex<[UUID: [String: Data]]>([:])
  }

  private let members = Members()

  private func reader() -> Snapshot.ReadMember {
    { [members] generation, revision, _ in
      guard let value = members.storage.withLock({ $0[generation]?[revision] }) else {
        throw Snapshot.Failure.changed
      }
      return value
    }
  }

  private func reopen(_ bytes: Data, in scope: Snapshot.Scope) throws -> Snapshot {
    try Snapshot.open(bytes, in: scope, using: key, readMember: reader())
  }

  private func root() async throws -> EncryptedDirectory {
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
    return EncryptedDirectory(root: proof)
  }

  private func listing(
    _ directory: EncryptedDirectory, ids: [String], folders: Bool = false,
    tag: String = #""one""#, length: Int = 49, partial: Bool = false
  ) async throws -> [EncryptedDirectoryEntry] {
    func entry(_ url: URL, _ id: String, _ folder: Bool) -> String {
      """
      <d:response><d:href>\(FileVersionsFixtures.escape(url.absoluteString))</d:href>
      <d:propstat><d:prop><oc:fileid>\(id)</oc:fileid>
      <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
      <d:getcontentlength>\(length)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
    }
    let current = entry(
      directory.url, String(decoding: directory.lineage.last!, as: UTF8.self), true)
    let children = ids.enumerated().map { offset, id in
      let suffix = String(offset, radix: 16)
      let name = String(repeating: "b", count: 26 - suffix.count) + suffix
      return entry(directory.url.appendingPathComponent(name), id, folders)
    }.joined()
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
      \(current)\(children)
      </d:multistatus>
      """
    let response = HTTPResponse(
      status: 207, body: Data(xml.utf8), url: directory.url,
      link: partial ? "<more>; rel=next" : nil)
    return try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([response])
    ).children(
      of: directory, credential: FileVersionsFixtures.credential, sessionEpoch: epoch,
      requireCompleteResponse: true, requireSession: {})
  }

  private func capture(
    _ root: EncryptedDirectory, start: EncryptedDirectory? = nil,
    only file: EncryptedFile? = nil, requireAccess: @MainActor () throws -> Void = {},
    list: @MainActor (EncryptedDirectory) async throws -> [EncryptedDirectoryEntry],
    decodeName: @MainActor (EncryptedDirectoryEntry) async throws -> String = { _ in "Test.txt" },
    body: EncryptedFileCiphertext? = nil,
    read: @MainActor () throws -> Void = {},
    progress: @MainActor (Int, Int) -> Void = { _, _ in }
  ) async throws -> Snapshot {
    let generation = UUID()
    return try await Snapshot.capture(
      root: root, proof: proofBytes, account: account, epoch: epoch,
      only: file, generation: generation,
      requireAccess: requireAccess, resolve: { start ?? root }, list: list,
      decodeName: decodeName,
      readAuthenticated: { _, _ in
        try read()
        return body ?? EncryptedFileCiphertext(bytes: self.ciphertext, expectedPlaintextBytes: 1)
      },
      writeMember: { revision, bytes in
        members.storage.withLock { $0[generation, default: [:]][revision] = bytes }
      }, readMember: reader(), progress: progress)
  }

  func testSnapshotReopensMediaAtTheCiphertextBudgetWithoutGrantingDraftAccess() async throws {
    let root = try await root()
    let size = Snapshot.maximumMediaCiphertextBytes
    let length = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(size))
    var framed = Data(ciphertext.prefix(RcloneCryptFileFraming.headerSize))
    framed.append(Data(repeating: 0x41, count: size - framed.count))
    let body = EncryptedFileCiphertext(bytes: framed, expectedPlaintextBytes: Int(length))
    let listing = try await listing(root, ids: ["media"], length: size)
    let file = try XCTUnwrap(listing[0].onlineMediaFile(named: "Archive.PDF"))
    XCTAssertNil(listing[0].file)
    XCTAssertThrowsError(
      try EncryptedOfflineFileIdentity(file: file, in: root, account: account, sessionEpoch: epoch))
    XCTAssertThrowsError(
      try EncryptedVaultDraftEnvelope.ciphertext(framed, expectedPlaintextBytes: Int(length)))
    let individual = try EncryptedOfflineFileIdentity(
      media: file, named: "Archive.PDF", in: root, account: account, sessionEpoch: epoch)
    let individualEnvelope = try EncryptedOfflineFileEnvelope.seal(
      body, for: individual, using: key)
    XCTAssertEqual(
      try EncryptedOfflineFileEnvelope.open(individualEnvelope, for: individual, using: key).bytes,
      framed)

    let snapshot = try await capture(
      root, only: file, list: { _ in listing }, decodeName: { _ in "Archive.PDF" }, body: body)
    let approval = try Snapshot.OfflineApproval(
      snapshot: snapshot, root: root, proof: proofBytes, account: account)
    let envelope = try snapshot.seal(using: key)
    XCTAssertLessThan(envelope.count, 1_024)
    let reopened = try reopen(envelope, in: approval.scope)
    try approval.requireSnapshot(reopened)
    let entry = try XCTUnwrap(reopened.entries.first)
    XCTAssertFalse(entry.supportsDraft)
    XCTAssertThrowsError(try reopened.draftTarget(for: entry))
    XCTAssertEqual(try reopened.content(for: entry).bytes, framed)
    XCTAssertEqual(
      try reopened.content(file, in: root, account: account, sessionEpoch: epoch)?.bytes, framed)
    XCTAssertThrowsError(
      try reopened.content(file, in: root, account: account, sessionEpoch: UUID()))
  }

  func testMediaAndMixedSnapshotsEnforceBudgetBeforeDownloading() async throws {
    let root = try await root()
    let cap = Snapshot.maximumMediaCiphertextBytes
    let oversize = try await listing(root, ids: ["one"], length: cap + 1)
    let tooManyBytes = try await listing(
      root, ids: (1...16).map(String.init), length: Snapshot.maximumBytes / 16 + 1)
    let largeText = try await listing(
      root, ids: ["text"], length: EncryptedOfflineFileEnvelope.maximumCiphertextBytes + 17)
    for (entries, name, expected) in [
      (oversize, "Image.PNG", Snapshot.Failure.tooLarge),
      (tooManyBytes, "Image.jpeg", Snapshot.Failure.tooLarge),
      (largeText, "Note.txt", Snapshot.Failure.unsupported),
    ] {
      do {
        _ = try await capture(
          root, list: { _ in entries }, decodeName: { _ in name },
          read: { XCTFail("An out-of-budget snapshot began reading files") })
        XCTFail("Accepted a snapshot beyond its budget")
      } catch {
        XCTAssertEqual(error as? Snapshot.Failure, expected)
      }
    }
    let exact = try await listing(
      root, ids: (1...16).map(String.init), length: Snapshot.maximumBytes / 16)
    var readReached = false
    do {
      _ = try await capture(
        root, list: { _ in exact }, decodeName: { _ in "Image.jpg" },
        read: {
          readReached = true
          throw CancellationError()
        })
      XCTFail("A cancelled capture returned a manifest")
    } catch is CancellationError {
      XCTAssertTrue(readReached)
    }
  }

  func testHEIFAndWebPCanBeSavedIndividuallyAndReopenedFromASnapshot() async throws {
    let root = try await root()
    let length = EncryptedOfflineFileEnvelope.maximumPlaintextBytes + 1
    let size = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: Int64(length))
    var framed = Data(ciphertext.prefix(RcloneCryptFileFraming.headerSize))
    framed.append(Data(repeating: 0x41, count: Int(size) - framed.count))
    let body = EncryptedFileCiphertext(bytes: framed, expectedPlaintextBytes: length)
    let files = try await listing(root, ids: ["media"], length: Int(size))
    for name in ["Camera.HEIF", "Photo.WEBP"] {
      let file = try XCTUnwrap(files[0].onlineMediaFile(named: name))
      let individual = try EncryptedOfflineFileIdentity(
        media: file, named: name, in: root, account: account, sessionEpoch: epoch)
      let envelope = try EncryptedOfflineFileEnvelope.seal(body, for: individual, using: key)
      XCTAssertEqual(
        try EncryptedOfflineFileEnvelope.open(envelope, for: individual, using: key).bytes, framed)

      let snapshot = try await capture(
        root, only: file, list: { _ in files }, decodeName: { _ in name }, body: body)
      let approval = try Snapshot.OfflineApproval(
        snapshot: snapshot, root: root, proof: proofBytes, account: account)
      let reopened = try reopen(snapshot.seal(using: key), in: approval.scope)
      try approval.requireSnapshot(reopened)
      let entry = try XCTUnwrap(reopened.entries.first)
      XCTAssertFalse(entry.supportsDraft)
      XCTAssertEqual(try reopened.content(for: entry).bytes, framed)
      XCTAssertEqual(
        try reopened.content(file, in: root, account: account, sessionEpoch: epoch)?.bytes, framed)
    }
  }

  func testManifestRemainsSmallBeyondOldAggregateAndRejectsMemberReplacement() async throws {
    let root = try await root()
    let length = 5 * 1_024 * 1_024
    let size = try Int(RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: Int64(length)))
    var media = Data(repeating: 7, count: size)
    media.replaceSubrange(0..<RcloneCryptFileFraming.headerSize, with: ciphertext.prefix(32))
    let files = try await listing(root, ids: ["one", "two"], length: size)
    let snapshot = try await capture(
      root, list: { _ in files }, decodeName: { _ in "Image.jpg" },
      body: EncryptedFileCiphertext(bytes: media, expectedPlaintextBytes: length))
    let manifest = try snapshot.seal(using: key)
    let reopened = try reopen(manifest, in: snapshot.scope)
    XCTAssertLessThan(manifest.count, 1_024)
    XCTAssertEqual(reopened.count, 2)
    let first = try XCTUnwrap(reopened.entries.first)
    XCTAssertEqual(try reopened.content(for: first).bytes, media)

    media[media.count - 1] ^= 1
    let altered = media
    let tampered = try Snapshot.open(manifest, in: snapshot.scope, using: key) { _, _, _ in altered
    }
    XCTAssertThrowsError(try tampered.content(for: first)) {
      XCTAssertEqual($0 as? Snapshot.Failure, .changed)
    }
    members.storage.withLock { $0[snapshot.generation] = nil }
    XCTAssertThrowsError(try reopened.content(for: first))
  }

  func testReadsLegacyInlineSnapshotAndReopensItsDraftBinding() async throws {
    struct LegacyMember: Codable {
      let path: String
      let bytes: Data
      let draftAddress: Data?
      let draftVersion: Data?
    }
    struct LegacySnapshot: Codable {
      let generation: UUID
      let files: [String: LegacyMember]
    }
    let root = try await root()
    let entry = try await listing(root, ids: ["one"])[0]
    let file = try XCTUnwrap(entry.file)
    let identity = try EncryptedOfflineFileIdentity(
      file: file, in: root, account: account, sessionEpoch: epoch)
    let binding =
      Data("raiun-vault-snapshot-v1\u{0}".utf8)
      + EncryptedOfflineFileIdentity.directoryFingerprint(root, proof: proofBytes)
    let scope = try Snapshot.Scope(root: root, proof: proofBytes, account: account)
    for supportsDraft in [false, true] {
      let legacy = LegacySnapshot(
        generation: UUID(),
        files: [
          identity.snapshotRevision: LegacyMember(
            path: entry.encodedName, bytes: ciphertext,
            draftAddress: supportsDraft ? identity.draftTarget.address : nil,
            draftVersion: supportsDraft ? identity.draftTarget.version : nil)
        ])
      let box = try AES.GCM.seal(
        PropertyListEncoder().encode(legacy), using: key, authenticating: binding)
      let restored = try Snapshot.open(XCTUnwrap(box.combined), in: scope, using: key)
      let row = try XCTUnwrap(restored.entries.first)
      XCTAssertEqual(restored.generation, legacy.generation)
      XCTAssertEqual(try restored.content(for: row).bytes, ciphertext)
      XCTAssertEqual(row.supportsDraft, supportsDraft)
      if supportsDraft {
        XCTAssertTrue(try restored.draftTarget(for: row).sameRevision(as: identity.draftTarget))
      }
    }
  }

  func testIndividualLargeMediaKeepsExistingVersionBindingAndDraftCap() async throws {
    let root = try await root()
    let length = 1_048_577
    let size = try Int(RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: Int64(length)))
    let files = try await listing(root, ids: ["one"], length: size)
    let file = try XCTUnwrap(files[0].onlineMediaFile(named: "Image.png"))
    var media = Data(repeating: 7, count: size)
    media.replaceSubrange(0..<RcloneCryptFileFraming.headerSize, with: ciphertext.prefix(32))
    let content = EncryptedFileCiphertext(bytes: media, expectedPlaintextBytes: length)
    let identity = try EncryptedOfflineFileIdentity(
      media: file, named: "Image.png", in: root, account: account, sessionEpoch: epoch)
    let envelope = try EncryptedOfflineFileEnvelope.seal(content, for: identity, using: key)
    XCTAssertEqual(
      try EncryptedOfflineFileEnvelope.open(envelope, for: identity, using: key).bytes, media)
    let revised = try await listing(root, ids: ["one"], tag: #""new""#, length: size)
    let next = try EncryptedOfflineFileIdentity(
      media: XCTUnwrap(revised[0].onlineMediaFile(named: "Image.png")),
      named: "Image.png", in: root, account: account, sessionEpoch: epoch)
    XCTAssertEqual(next.cacheName, identity.cacheName)
    XCTAssertThrowsError(try EncryptedOfflineFileEnvelope.open(envelope, for: next, using: key))
    XCTAssertThrowsError(
      try EncryptedOfflineFileIdentity(
        media: file, named: "Note.txt", in: root, account: account, sessionEpoch: epoch))
    XCTAssertThrowsError(
      try EncryptedVaultDraftEnvelope.ciphertext(media, expectedPlaintextBytes: length))
  }

  func testSingleFileSnapshotRequiresReviewedVersionAndSkipsOtherChildren() async throws {
    let root = try await root()
    let siblings = try await listing(root, ids: ["one", "two"])
    let selected = try XCTUnwrap(siblings[1].file)
    var reads = 0
    let snapshot = try await capture(
      root, only: selected, list: { _ in siblings }, read: { reads += 1 })
    XCTAssertEqual(snapshot.entries.map(\.encodedPath), [[siblings[1].encodedName]])
    XCTAssertEqual(reads, 1)
    let changed = try await listing(root, ids: ["one", "two"], tag: #""later""#)
    for entries in [changed, Array(siblings.prefix(1)), siblings + [siblings[1]]] {
      do {
        _ = try await capture(
          root, only: selected, list: { _ in entries }, read: { XCTFail("Unexpected download") })
        XCTFail("Accepted an unverified selection")
      } catch Snapshot.Failure.changed {}
    }
  }

  func testOfflineEditResumesOnlineWithoutRebasingAfterRepin() async throws {
    let root = try await root()
    let files = try await listing(root, ids: ["one", "two"])
    let first = try await capture(root, list: { _ in files })
    let saved = try reopen(first.seal(using: key), in: first.scope)
    let row = try XCTUnwrap(saved.entries.first { $0.encodedPath.last == files[0].encodedName })
    let other = try XCTUnwrap(saved.entries.first { $0.encodedPath.last == files[1].encodedName })
    let offline = try saved.draftTarget(for: row)
    let live = try EncryptedOfflineFileIdentity(
      file: XCTUnwrap(files.first?.file), in: root, account: account, sessionEpoch: epoch)
    XCTAssertTrue(offline.sameRevision(as: live.draftTarget))
    let digest = Data(SHA256.hash(data: ciphertext))
    let edit = try EncryptedVaultDraftEnvelope.draft(
      saved.content(for: row), for: offline, originalDigest: digest, previous: nil)
    let bytes = try EncryptedVaultDraftEnvelope.seal(edit, for: offline, using: key)
    XCTAssertThrowsError(
      try EncryptedVaultDraftEnvelope.open(bytes, for: saved.draftTarget(for: other), using: key))
    let resumed = try EncryptedVaultDraftEnvelope.open(bytes, for: live.draftTarget, using: key)
    XCTAssertTrue(resumed.matches(live.draftTarget))

    let revised = try await listing(root, ids: ["one"], tag: #""later""#)
    let next = try await capture(root, list: { _ in revised })
    XCTAssertThrowsError(try next.draftTarget(for: row))
    let updated = try next.draftTarget(for: XCTUnwrap(next.entries.first))
    let retained = try EncryptedVaultDraftEnvelope.open(bytes, for: updated, using: key)
    XCTAssertFalse(retained.matches(updated))
    let second = try EncryptedVaultDraftEnvelope.draft(
      retained.ciphertext, for: updated, originalDigest: Data(repeating: 0, count: 32),
      previous: retained)
    XCTAssertFalse(second.matches(updated))
    XCTAssertTrue(second.matches(live.draftTarget))
    XCTAssertEqual(second.originalDigest, digest)
  }

  func testNestedSnapshotReopensOnlyWithExactProofAndListedRevision() async throws {
    let root = try await root()
    let folders = try await listing(root, ids: ["child"], folders: true)
    let child = try XCTUnwrap(folders.first?.folder)
    let files = try await listing(child, ids: ["one", "two"])
    var visits = 0
    var progress: [Int] = []
    let snapshot = try await capture(
      root,
      list: { directory in
        visits += 1
        if directory.sameVaultLocation(as: root) { return folders }
        return visits > 2 ? Array(files.reversed()) : files
      },
      progress: { done, count in
        XCTAssertEqual(count, 2)
        progress.append(done)
      })
    XCTAssertEqual(visits, 4)
    XCTAssertEqual(progress, [0, 1, 2])
    let envelope = try snapshot.seal(using: key)
    let restored = try reopen(envelope, in: snapshot.scope)
    XCTAssertEqual(restored.count, 2)
    XCTAssertEqual(restored.entries.count, 2)
    for entry in restored.entries {
      XCTAssertEqual(entry.encodedPath.count, 2)
      XCTAssertEqual(try restored.content(for: entry).bytes, ciphertext)
    }
    let again = try await capture(root, start: child, list: { _ in files })
    XCTAssertThrowsError(try again.content(for: XCTUnwrap(restored.entries.first)))
    XCTAssertNil(envelope.range(of: Data(folders[0].encodedName.utf8)))
    XCTAssertEqual(restored.generation, snapshot.generation)
    let identity = try EncryptedOfflineFileIdentity(
      file: XCTUnwrap(files.first?.file), in: child, account: account, sessionEpoch: epoch)
    XCTAssertEqual(try restored.content(for: identity)?.bytes, ciphertext)
    let newer = try await listing(child, ids: ["one"], tag: #""two""#)
    let changed = try EncryptedOfflineFileIdentity(
      file: XCTUnwrap(newer.first?.file), in: child, account: account, sessionEpoch: epoch)
    XCTAssertNil(try restored.content(for: changed))
    let otherScope = try Snapshot.Scope(root: root, proof: Data([4]), account: account)
    XCTAssertThrowsError(try Snapshot.open(envelope, in: otherScope, using: key))
    XCTAssertThrowsError(
      try Snapshot.open(
        envelope, in: snapshot.scope,
        using: SymmetricKey(data: Data(repeating: 1, count: 32))))
    var corrupted = envelope
    corrupted[0] ^= 1
    XCTAssertThrowsError(try Snapshot.open(corrupted, in: snapshot.scope, using: key))
    XCTAssertThrowsError(try Snapshot.Scope(root: child, proof: proofBytes, account: account))
    XCTAssertFalse(snapshot.scope.belongs(to: "unrelated"))
  }

  func testOfflineApprovalSurvivesRelaunchButRejectsRollbacksAndStaleConsent() async throws {
    let root = try await root()
    let files = try await listing(root, ids: ["one"])
    let previous = try await capture(root, list: { _ in files })
    let snapshot = try await capture(root, list: { _ in files })
    let saved = try snapshot.seal(using: key)
    let date = Date(timeIntervalSinceReferenceDate: 820_000_000.123)
    func approve() throws -> Snapshot.OfflineApproval {
      try Snapshot.OfflineApproval(
        snapshot: snapshot, root: root, proof: proofBytes, account: account, savedAt: date)
    }
    let approval = try approve()
    let anchor = try approval.seal(using: key)
    XCTAssertNil(anchor.range(of: proofBytes))
    XCTAssertNil(anchor.range(of: Data(account.server.absoluteString.utf8)))
    XCTAssertLessThanOrEqual(anchor.count, Snapshot.OfflineApproval.maximumStoredBytes)
    let reopened = try Snapshot.OfflineApproval(opening: anchor, accountID: account.id, using: key)
    XCTAssertEqual(reopened, approval)
    XCTAssertEqual(reopened.savedAt, date)
    XCTAssertEqual(reopened.opaqueProof, proofBytes)
    XCTAssertEqual(reopened.scope.cacheName, snapshot.scope.cacheName)
    XCTAssertEqual(reopened.generation, snapshot.generation)
    try reopened.requireAccount(account)
    let local = try reopen(saved, in: reopened.scope)
    try reopened.requireSnapshot(local)
    XCTAssertEqual(try local.content(for: XCTUnwrap(local.entries.first)).bytes, ciphertext)

    // A genuine old file in the exact same vault must still fail the Keychain generation.
    let old = try reopen(previous.seal(using: key), in: reopened.scope)
    XCTAssertThrowsError(try reopened.requireSnapshot(old))
    XCTAssertNotEqual(try approve(), approval)
  }

  func testOfflineApprovalRejectsDifferentSignInServerProofAndDamagedAnchor() async throws {
    let root = try await root()
    let files = try await listing(root, ids: ["one"])
    let snapshot = try await capture(root, list: { _ in files })
    let approval = try Snapshot.OfflineApproval(
      snapshot: snapshot, root: root, proof: proofBytes, account: account)
    let other = CloudAccount(id: "different", server: account.server, displayName: "Other")
    let moved = CloudAccount(
      id: account.id, server: account.server.appendingPathComponent("other"), displayName: "Moved")
    for wrong in [other, moved] {
      XCTAssertThrowsError(try approval.requireAccount(wrong))
      XCTAssertThrowsError(
        try Snapshot.OfflineApproval(
          snapshot: snapshot, root: root, proof: proofBytes, account: wrong))
    }
    for wrong in [Data(), Data([2]), Data(repeating: 1, count: 257)] {
      XCTAssertThrowsError(
        try Snapshot.OfflineApproval(snapshot: snapshot, root: root, proof: wrong, account: account)
      )
    }
    var bytes = try approval.seal(using: key)
    XCTAssertThrowsError(
      try Snapshot.OfflineApproval(opening: bytes, accountID: other.id, using: key))
    XCTAssertThrowsError(
      try Snapshot.OfflineApproval(
        opening: bytes, accountID: account.id,
        using: SymmetricKey(data: Data(repeating: 7, count: 32))))
    XCTAssertThrowsError(try Snapshot.open(bytes, in: approval.scope, using: key))
    bytes[bytes.count - 1] ^= 1
    XCTAssertThrowsError(
      try Snapshot.OfflineApproval(opening: bytes, accountID: account.id, using: key))
    XCTAssertThrowsError(
      try Snapshot.OfflineApproval(
        opening: Data(count: Snapshot.OfflineApproval.maximumStoredBytes + 1),
        accountID: account.id, using: key))
  }

  func testSubfolderSnapshotDoesNotIncludeSiblings() async throws {
    let root = try await root()
    let folders = try await listing(root, ids: ["first", "other"], folders: true)
    let child = try XCTUnwrap(folders.first?.folder)
    let files = try await listing(child, ids: ["one"])
    let snapshot = try await capture(root, start: child) { directory in
      XCTAssertTrue(directory.sameVaultLocation(as: child))
      return files
    }
    XCTAssertEqual(snapshot.count, 1)
  }

  func testChangeDuringDownloadRejectsSnapshotEvenIfLengthIsUnchanged() async throws {
    let root = try await root()
    let before = try await listing(root, ids: ["one"])
    let revisions = try await listing(root, ids: ["one"], tag: #""two""#)
    let replacements = try await listing(root, ids: ["other"])
    for after in [revisions, replacements, []] {
      var runs = 0
      do {
        _ = try await capture(
          root,
          list: { _ in
            runs += 1
            return runs == 1 ? before : after
          })
        XCTFail("Accepted a changed directory")
      } catch { XCTAssertEqual(error as? Snapshot.Failure, .changed) }
      XCTAssertEqual(runs, 2)
    }
  }

  func testIncompleteListingAndUnversionedFilesFailBeforeDownloads() async throws {
    let root = try await root()
    for partial in [true, false] {
      do {
        _ = try await capture(
          root,
          list: { directory in
            try await self.listing(directory, ids: ["one"], tag: #"W/"tag""#, partial: partial)
          }, read: { XCTFail("Unverified entry was downloaded") })
        XCTFail("Accepted an incomplete listing or weak version")
      } catch {
        if partial {
          XCTAssertEqual(error as? CloudError, .invalidResponse)
        } else {
          XCTAssertEqual(error as? Snapshot.Failure, .unsupported)
        }
      }
    }
  }

  func testCrossFolderAliasesAndOversizeTreesFailBeforeDownload() async throws {
    let root = try await root()
    let folders = try await listing(root, ids: ["first", "other"], folders: true)
    do {
      _ = try await capture(
        root,
        list: { directory in
          if directory.sameVaultLocation(as: root) { return folders }
          return try await self.listing(directory, ids: ["reused-id"])
        }, read: { XCTFail("Ambiguous entry was downloaded") })
      XCTFail("Accepted one ID at multiple paths")
    } catch { XCTAssertEqual(error as? Snapshot.Failure, .changed) }

    for (count, folder) in [(129, false), (64, true)] {
      let entries = try await listing(
        root, ids: (0..<count).map(String.init), folders: folder)
      do {
        _ = try await capture(
          root, list: { _ in entries }, read: { XCTFail("Exceeded the budget") })
        XCTFail("Expected bounded rejection")
      } catch { XCTAssertEqual(error as? Snapshot.Failure, .tooLarge) }
    }
  }

  func testLostAccessOrFailedAuthenticationCannotPublishPartialResults() async throws {
    let root = try await root()
    let files = try await listing(root, ids: ["first", "second"])
    for revoke in [true, false] {
      var admitted = true
      var reads = 0
      var completed = 0
      do {
        _ = try await capture(
          root, requireAccess: { if !admitted { throw CancellationError() } },
          list: { _ in files },
          read: {
            reads += 1
            if revoke { admitted = false } else if reads == 2 { throw Snapshot.Failure.invalid }
          }, progress: { done, _ in completed = done })
        XCTFail("Published a partial snapshot")
      } catch {
        if revoke {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? Snapshot.Failure, .invalid)
        }
      }
      XCTAssertEqual(completed, revoke ? 0 : 1)
      XCTAssertEqual(reads, revoke ? 1 : 2)
    }
  }
}
