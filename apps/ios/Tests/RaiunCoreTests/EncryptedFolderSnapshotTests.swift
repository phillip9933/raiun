import CryptoKit
import Foundation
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
    requireAccess: @MainActor () throws -> Void = {},
    list: @MainActor (EncryptedDirectory) async throws -> [EncryptedDirectoryEntry],
    read: @MainActor () throws -> Void = {},
    progress: @MainActor (Int, Int) -> Void = { _, _ in }
  ) async throws -> Snapshot {
    try await Snapshot.capture(
      root: root, proof: proofBytes, account: account, epoch: epoch,
      requireAccess: requireAccess, resolve: { start ?? root }, list: list,
      validateName: { _ in },
      readAuthenticated: { _, _ in
        try read()
        return EncryptedFileCiphertext(bytes: self.ciphertext, expectedPlaintextBytes: 1)
      }, progress: progress)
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
    let restored = try Snapshot.open(envelope, in: snapshot.scope, using: key)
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
    let local = try Snapshot.open(saved, in: reopened.scope, using: key)
    try reopened.requireSnapshot(local)
    XCTAssertEqual(try local.content(for: XCTUnwrap(local.entries.first)).bytes, ciphertext)

    // A genuine old file in the exact same vault must still fail the Keychain generation.
    let old = try Snapshot.open(previous.seal(using: key), in: reopened.scope, using: key)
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

    for (count, folder, length) in [(129, false, 49), (64, true, 49), (32, false, 262_240)] {
      let entries = try await listing(
        root, ids: (0..<count).map(String.init), folders: folder, length: length)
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
