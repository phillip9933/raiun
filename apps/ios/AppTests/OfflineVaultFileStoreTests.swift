#if RAIUN_VAULT_LINKED
  import CryptoKit
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class OfflineVaultFileStoreTests: XCTestCase {
    func testSnapshotApprovalKeychainEnforcesSizeAndRefusesReplacement() throws {
      let keychain = VaultSnapshotKeychain(accountID: UUID().uuidString)
      guard try keychain.read() == nil else { return XCTFail("Expected an unused fixture ID") }
      defer { XCTAssertNoThrow(try keychain.remove()) }

      let limit = EncryptedFolderSnapshot.OfflineApproval.maximumStoredBytes
      XCTAssertThrowsError(try keychain.insert(Data()))
      XCTAssertThrowsError(try keychain.insert(Data(repeating: 0x53, count: limit + 1)))
      XCTAssertNil(try keychain.read())

      let original = Data(repeating: 0x41, count: limit)
      try keychain.insert(original)
      XCTAssertEqual(try keychain.read(), original)
      XCTAssertThrowsError(try keychain.insert(Data([0x42]))) {
        XCTAssertEqual($0 as? EncryptedFolderSnapshot.Failure, .changed)
      }
      XCTAssertEqual(try keychain.read(), original)
      try keychain.remove()
      XCTAssertNil(try keychain.read())
    }

    func testAccountRemovalClearsOnlyItsSnapshotApprovalAndCanRepeat() throws {
      let library = try fixtureLibrary()
      defer { try? FileManager.default.removeItem(at: library) }
      let first = UUID().uuidString
      let second = UUID().uuidString
      let removed = VaultSnapshotKeychain(accountID: first)
      let preserved = VaultSnapshotKeychain(accountID: second)
      guard try removed.read() == nil, try preserved.read() == nil else {
        return XCTFail("Expected unused fixture IDs")
      }
      defer {
        XCTAssertNoThrow(try removed.remove())
        XCTAssertNoThrow(try preserved.remove())
      }
      try removed.insert(Data([0x11]))
      try preserved.insert(Data([0x22]))
      XCTAssertEqual(try removed.read(), Data([0x11]))
      XCTAssertEqual(try preserved.read(), Data([0x22]))

      // The approval must also be removed if the snapshot file is already gone.
      let store = OfflineVaultFileStore(library: library, accountID: first)
      try store.removeAccount()
      XCTAssertNil(try removed.read())
      XCTAssertEqual(try preserved.read(), Data([0x22]))
      try store.removeAccount()
      XCTAssertNil(try removed.read())
      XCTAssertEqual(try preserved.read(), Data([0x22]))
    }

    func testAccountRemovalIsRepeatableAndPreservesOtherCiphertext() throws {
      let library = try fixtureLibrary()
      defer { try? FileManager.default.removeItem(at: library) }
      let first = UUID().uuidString
      let other = UUID().uuidString
      let removed = try fixtureAccount(first, library: library)
      let preserved = try fixtureAccount(other, library: library)

      let store = OfflineVaultFileStore(library: library, accountID: first)
      try store.removeAccount()
      try store.removeAccount()

      XCTAssertFalse(
        FileManager.default.fileExists(atPath: removed.deletingLastPathComponent().path))
      XCTAssertEqual(try Data(contentsOf: preserved), Data([1, 2, 3]))
    }

    func testAccountRemovalRefusesToFollowASymlink() throws {
      let library = try fixtureLibrary()
      defer { try? FileManager.default.removeItem(at: library) }
      let removedAccount = UUID().uuidString
      let other = try fixtureAccount(UUID().uuidString, library: library)
      let alias = accountDirectory(removedAccount, library: library)
      try FileManager.default.createSymbolicLink(
        at: alias, withDestinationURL: other.deletingLastPathComponent())

      let store = OfflineVaultFileStore(library: library, accountID: removedAccount)
      XCTAssertThrowsError(try store.removeAccount())
      XCTAssertEqual(try Data(contentsOf: other), Data([1, 2, 3]))
    }

    func testSnapshotMemberPublicationKeepsPreviousGenerationUntilCommit() async throws {
      let library = try fixtureLibrary()
      let account = CloudAccount(
        id: UUID().uuidString, server: URL(string: "https://cloud.example.test")!,
        displayName: "Test")
      let store = OfflineVaultFileStore(library: library, accountID: account.id)
      defer {
        XCTAssertNoThrow(try store.removeAccount())
        try? FileManager.default.removeItem(at: library)
      }
      let (root, proof, epoch, entries) = try await Self.snapshotFixture(account: account)
      let scope = try EncryptedFolderSnapshot.Scope(root: root, proof: proof, account: account)
      let content = try EncryptedVaultDraftEnvelope.ciphertext(
        try XCTUnwrap(
          Data(
            base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")),
        expectedPlaintextBytes: 1)

      func capture(_ stage: OfflineVaultFileStore.SnapshotMembers) async throws
        -> EncryptedFolderSnapshot
      {
        try await EncryptedFolderSnapshot.capture(
          root: root, proof: proof, account: account, epoch: epoch, generation: stage.generation,
          requireAccess: {}, resolve: { root }, list: { _ in entries },
          decodeName: { _ in "Note.txt" },
          readAuthenticated: { _, _ in content }, writeMember: { try stage.write($0, bytes: $1) },
          readMember: stage.read, progress: { _, _ in })
      }

      let firstStage = try store.beginSnapshotMembers(in: scope, expected: nil)
      let first = try await capture(firstStage)
      XCTAssertNil(try store.snapshot(in: scope))
      try store.replaceSnapshot(in: scope, expected: nil, with: first, staged: firstStage)
      store.finishSnapshotMembers(firstStage, in: scope, published: true)
      let approval = try store.enableOfflineSnapshot(
        first, root: root, proof: proof, account: account)
      let before = try store.openOfflineSnapshot(approval, account: account)
      let oldEntry = try XCTUnwrap(before.entries.first)

      let interrupted = try store.beginSnapshotMembers(in: scope, expected: first.generation)
      let abandoned = try await capture(interrupted)
      XCTAssertThrowsError(try store.beginSnapshotMembers(in: scope, expected: first.generation))
      store.finishSnapshotMembers(interrupted, in: scope, published: false)
      XCTAssertThrowsError(try abandoned.content(for: XCTUnwrap(abandoned.entries.first)))
      XCTAssertEqual(try before.content(for: oldEntry).bytes, content.bytes)
      XCTAssertEqual(
        try store.openOfflineSnapshot(approval, account: account).generation, first.generation)

      let replacement = try store.beginSnapshotMembers(in: scope, expected: first.generation)
      store.finishSnapshotMembers(interrupted, in: scope, published: false)
      let next = try await capture(replacement)
      XCTAssertThrowsError(
        try store.replaceSnapshot(in: scope, expected: UUID(), with: next, staged: replacement))
      try store.replaceSnapshot(
        in: scope, expected: first.generation, with: next, staged: replacement)
      // Even an ambiguous publication acknowledgement keeps the referenced stage.
      store.finishSnapshotMembers(replacement, in: scope, published: false)
      XCTAssertNil(try store.offlineApproval(for: account))
      XCTAssertThrowsError(try before.content(for: oldEntry))
      let current = try XCTUnwrap(store.snapshot(in: scope))
      XCTAssertEqual(
        try current.content(for: XCTUnwrap(current.entries.first)).bytes, content.bytes)
      try store.replaceSnapshot(in: scope, expected: next.generation, with: nil, staged: nil)
      XCTAssertNil(try store.snapshot(in: scope))
      XCTAssertThrowsError(try current.content(for: XCTUnwrap(current.entries.first)))
    }

    private static func snapshotFixture(account: CloudAccount) async throws
      -> (EncryptedDirectory, Data, UUID, [EncryptedDirectoryEntry])
    {
      let url = account.server.appendingPathComponent("dav/spaces/test")
      let token =
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So"
        + "6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
      let graph = """
        {"value":[{"id":"vault","name":"Test","root":{"id":"root","webDavUrl":"\(url.absoluteString)"},
        "@libre.graph.contentType":"application/vnd.opencloud.vault"}]}
        """
      let root = """
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
        <d:resourcetype><d:collection/></d:resourcetype><oc:fileid>root</oc:fileid>
        <v:integrity-id>\(token)</v:integrity-id></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
      let leaf = url.appendingPathComponent("9cmn80lns8obm4t3koceogil20")
      let file = """
        <d:response><d:href>\(leaf.absoluteString)</d:href><d:propstat><d:prop><d:resourcetype/>
        <oc:fileid>one</oc:fileid><d:getcontentlength>49</d:getcontentlength><d:getetag>"one"</d:getetag>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
      func response(_ body: String) -> HTTPResponse {
        HTTPResponse(
          status: 207,
          body: Data(
            """
            <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
            \(body)</d:multistatus>
            """.utf8), url: url)
      }
      let childRoot = root.replacingOccurrences(
        of: "<v:integrity-id>\(token)</v:integrity-id>", with: "")
      let transport = SnapshotStoreTransport([
        HTTPResponse(status: 200, body: Data(graph.utf8)), response(root),
        response(childRoot + file),
      ])
      let locator = EncryptedSpaceLocator(
        accountID: account.id, server: account.server, id: "vault", name: "Test",
        rootItemID: "root", advertisedRoot: url)
      let credential = AccessCredential.basic(username: "fixture", password: "synthetic")
      let wire = try await EncryptedSpaceRootProofClient(account: account, transport: transport)
        .fetch(for: locator, credential: credential)
      let directory = EncryptedDirectory(root: wire)
      let epoch = UUID()
      let entries = try await EncryptedSpaceDirectoryClient(account: account, transport: transport)
        .children(of: directory, credential: credential, sessionEpoch: epoch, requireSession: {})
      return (directory, wire.opaqueProof, epoch, entries)
    }

    private func fixtureLibrary() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      let directory = root.appendingPathComponent("Offline vault files", isDirectory: true)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      return root
    }

    private func fixtureAccount(_ account: String, library: URL) throws -> URL {
      let directory = accountDirectory(account, library: library)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let file = directory.appendingPathComponent("synthetic.sealed")
      try Data([1, 2, 3]).write(to: file)
      return file
    }

    private func accountDirectory(_ account: String, library: URL) -> URL {
      let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
      return library.appendingPathComponent("Offline vault files", isDirectory: true)
        .appendingPathComponent(digest, isDirectory: true)
    }
  }

  private actor SnapshotStoreTransport: HTTPTransport {
    private var responses: [HTTPResponse]

    init(_ responses: [HTTPResponse]) { self.responses = responses }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      guard !responses.isEmpty else { throw CloudError.invalidResponse }
      return responses.removeFirst()
    }
  }
#endif
