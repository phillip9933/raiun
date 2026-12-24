import CryptoKit
import Foundation
import XCTest

@testable import RaiunCore

final class EncryptedVaultImportTests: XCTestCase {
  func testUniqueLabelsKeepExtensionsAndRefuseUnsafeNames() async throws {
    let fixture = try await VaultImportFixture()
    let review = try fixture.review()
    XCTAssertEqual(review.name, "Résumé-" + review.id.uuidString.lowercased() + ".ZIP")
    XCTAssertTrue(review.matchesDestination(fixture.directory))
    XCTAssertFalse(review.matchesDestination(fixture.root))
    let dotless = try fixture.review("LICENSE")
    XCTAssertEqual(dotless.name, "LICENSE-" + dotless.id.uuidString.lowercased())
    XCTAssertNotEqual(review.receiptID.storageName, dotless.receiptID.storageName)
    XCTAssertNotEqual(
      review.receiptID.storageName,
      VaultMutationName.receiptID(review.id, domain: "raiun-vault-folder-create-v1").storageName)
    for label in ["../outside", "bad／name", "nul.txt", "trailing.", "hidden.vault", "bad:name"] {
      XCTAssertThrowsError(try fixture.review(label))
    }
  }

  func testPreparedReceiptSurvivesReopeningAndSendsOneConditionalPut() async throws {
    let fixture = try await VaultImportFixture()
    let review = try fixture.review()
    let receipt = try await fixture.prepare(review)
    XCTAssertEqual(receipt.nonce, review.id)
    let key = SymmetricKey(data: Data(repeating: 42, count: 32))
    let sealed = try review.receiptID.seal(receipt, accountID: fixture.account.id, key: key)
    let reopened = try review.receiptID.open(sealed, accountID: fixture.account.id, key: key)
    XCTAssertEqual(reopened, receipt)
    XCTAssertEqual(reopened.pendingOriginal(in: fixture.directory)?.encodedName, fixture.leaf)
    XCTAssertNil(reopened.pendingOriginal(in: fixture.root))
    let before = await fixture.server.methods
    XCTAssertTrue(before.isEmpty)
    try await fixture.submit(reopened)
    let methods = await fixture.server.methods
    XCTAssertEqual(methods, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET"])
    let put = await fixture.server.put
    XCTAssertEqual(put?.url, fixture.directory.url.appendingPathComponent(fixture.leaf))
    XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(put?.value(forHTTPHeaderField: "If-Match"))
    let readback = await fixture.server.readback
    XCTAssertEqual(readback?.value(forHTTPHeaderField: "If-Match"), "\"created\"")
  }

  func testPrepareRefusesFilesOutsideTheSharedStreamingBounds() async throws {
    let fixture = try await VaultImportFixture()
    let review = try fixture.review()
    let encodedName = fixture.leaf
    for size in [0, EncryptedCameraSelection.maximumBytes + 1] {
      do {
        _ = try await review.prepare(ciphertext: fixture.ciphertext, plaintextBytes: size) { _ in
          encodedName
        }
        XCTFail("Out-of-bounds length was admitted")
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .invalidStage)
      }
    }
  }

  func testLargerImportReceiptKeepsItsExactSizeOnDisk() async throws {
    let fixture = try await VaultImportFixture()
    let review = try fixture.review()
    let bytes = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: 512 * 1_024 * 1_024 + 1)
    let receipt = EncryptedCameraUploadReceipt(
      nonce: review.id,
      recovery: .init(
        directoryDigest: EncryptedCameraUploadReceipt.Recovery.fingerprint(fixture.directory),
        encodedName: fixture.leaf, size: bytes, ciphertextDigest: Data(repeating: 3, count: 32)))
    let key = SymmetricKey(data: Data(repeating: 42, count: 32))
    let sealed = try review.receiptID.seal(receipt, accountID: fixture.account.id, key: key)
    let reopened = try review.receiptID.open(sealed, accountID: fixture.account.id, key: key)
    XCTAssertEqual(reopened, receipt)
    XCTAssertEqual(reopened.pendingOriginal(in: fixture.directory)?.size, bytes)
  }

  func testRejectsInvalidEncodingWrongFolderAccountAndSameSizeChangesWithoutNetwork() async throws {
    let fixture = try await VaultImportFixture()
    let review = try fixture.review()
    do {
      _ = try await fixture.prepare(review, as: "../invalid")
      XCTFail("Invalid encoded target was admitted")
    } catch let error as EncryptedCameraCreateError {
      XCTAssertEqual(error, .reviewRequired)
    }
    let receipt = try await fixture.prepare(review)
    let other = CloudAccount(id: "other", server: fixture.account.server, displayName: "Other")
    XCTAssertThrowsError(
      try EncryptedVaultImport(label: "Report", directory: fixture.directory, account: other))
    do {
      try await fixture.submit(receipt, to: fixture.root)
      XCTFail("A receipt admitted a different folder")
    } catch let error as EncryptedCameraCreateError {
      XCTAssertEqual(error, .reviewRequired)
    }
    do {
      try await fixture.submit(receipt, account: other)
      XCTFail("A receipt admitted a different account")
    } catch let error as EncryptedSpaceProofError {
      XCTAssertEqual(error, .staleLocator)
    }
    var changed = fixture.bytes
    changed[changed.count - 1] ^= 1
    try changed.write(to: fixture.ciphertext)
    do {
      try await fixture.submit(receipt)
      XCTFail("Same-size changes invalidated after preparation reached the network")
    } catch let error as EncryptedCameraCreateError {
      XCTAssertEqual(error, .invalidStage)
    }
    let methods = await fixture.server.methods
    XCTAssertTrue(methods.isEmpty)
  }

  func testOccupiedAndRevokedRequestsNeverWrite() async throws {
    for scenario: VaultImportServer.Scenario in [.occupied, .revoked] {
      let fixture = try await VaultImportFixture(scenario)
      let receipt = try await fixture.prepare(fixture.review())
      do {
        try await fixture.submit(receipt)
        XCTFail("An occupied target or revoked session reached a write")
      } catch {
        let methods = await fixture.server.methods
        XCTAssertEqual(methods, scenario == .occupied ? ["PROPFIND"] : ["PROPFIND", "RESERVE"])
      }
    }
  }

  func testLostReplyAndBadReadbackCannotReplayTheReservedImport() async throws {
    for scenario: VaultImportServer.Scenario in [.lostReply, .badReadback] {
      let fixture = try await VaultImportFixture(scenario)
      let receipt = try await fixture.prepare(fixture.review())
      for _ in 0..<2 {
        do {
          try await fixture.submit(receipt)
          XCTFail("An uncertain import was reported as verified")
        } catch let error as EncryptedCameraCreateError {
          if scenario == .badReadback {
            XCTAssertTrue(error == .reviewRequired || error == .occupied)
          } else {
            XCTAssertEqual(error, .reviewRequired)
          }
        }
      }
      let methods = await fixture.server.methods
      XCTAssertEqual(methods.filter { $0 == "RESERVE" }.count, 1)
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
      XCTAssertEqual(methods.filter { $0 == "GET" }.count, scenario == .badReadback ? 1 : 0)
    }
  }
}

private struct VaultImportFixture {
  let account = EncryptedSpaceFixtures.account
  let credential = FileVersionsFixtures.credential
  let bytes = Data(
    base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")!
  let leaf = String(repeating: "b", count: 26)
  let root: EncryptedDirectory
  let directory: EncryptedDirectory
  let server: VaultImportServer
  private let scratch: Scratch

  var ciphertext: URL { scratch.directory.appendingPathComponent("encrypted") }

  init(_ scenario: VaultImportServer.Scenario = .accepted) async throws {
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: credential)
    root = EncryptedDirectory(root: proof)
    let parent = root.url.appendingPathComponent(String(repeating: "a", count: 26))
    let listed = VaultImportServer.listing(
      at: root.url, id: "root",
      children: [VaultImportServer.row(parent, id: "parent", folder: true)])
    let parents = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([listed])
    ).children(of: root, credential: credential, requireSession: {})
    directory = try XCTUnwrap(parents.first?.folder)
    let target = parent.appendingPathComponent(leaf)
    server = VaultImportServer(parent: parent, target: target, bytes: bytes, scenario: scenario)
    scratch = try Scratch()
    try bytes.write(to: ciphertext)
  }

  func review(_ label: String = "Résumé.ZIP") throws -> EncryptedVaultImport {
    try EncryptedVaultImport(label: label, directory: directory, account: account)
  }

  func prepare(_ review: EncryptedVaultImport, as encoded: String? = nil) async throws
    -> EncryptedCameraUploadReceipt
  {
    let size = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(bytes.count))
    let encodedName = encoded ?? leaf
    return try await review.prepare(ciphertext: ciphertext, plaintextBytes: size) { _ in
      encodedName
    }
  }

  func submit(
    _ receipt: EncryptedCameraUploadReceipt, to destination: EncryptedDirectory? = nil,
    account other: CloudAccount? = nil
  ) async throws {
    let server = self.server
    try await EncryptedVaultImport.submit(
      receipt, in: destination ?? directory, account: other ?? account,
      credential: credential, ciphertext: ciphertext,
      requireSession: { try await server.requireSession() },
      reserve: { try await server.reserve() },
      writer: EncryptedCameraCreateClient(
        account: account, transport: server, download: server, upload: server,
        supportsCreate: { _ in false }))
  }

  private final class Scratch {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    init() throws {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
  }
}

private actor VaultImportServer: HTTPTransport, FileUploadTransport, FileDownloadTransport {
  enum Scenario { case accepted, occupied, revoked, lostReply, badReadback }

  let parent: URL
  let target: URL
  let bytes: Data
  let scenario: Scenario
  private var reserved = false
  private(set) var methods: [String] = []
  private(set) var put: URLRequest?
  private(set) var readback: URLRequest?

  init(parent: URL, target: URL, bytes: Data, scenario: Scenario) {
    self.parent = parent
    self.target = target
    self.bytes = bytes
    self.scenario = scenario
  }

  func reserve() throws {
    guard !reserved else { throw EncryptedCameraCreateError.reviewRequired }
    reserved = true
    methods.append("RESERVE")
  }

  func requireSession() throws {
    if scenario == .revoked && reserved { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    guard request.httpMethod == "PROPFIND", request.url == parent else {
      throw CloudError.invalidResponse
    }
    methods.append("PROPFIND")
    var children: [String] = []
    if scenario == .occupied {
      let upper = parent.appendingPathComponent(target.lastPathComponent.uppercased())
      children = [Self.row(upper, id: "already", folder: false, size: bytes.count)]
    } else if put != nil && scenario != .lostReply {
      children = [Self.row(target, id: "created", folder: false, size: bytes.count)]
    }
    return Self.listing(at: parent, id: "parent", children: children)
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int) throws
    -> FileUploadResponse
  {
    guard reserved, put == nil, request.url == target, try Data(contentsOf: source) == bytes
    else { throw CloudError.invalidResponse }
    put = request
    methods.append("PUT")
    if scenario == .lostReply { throw CloudError.network }
    return FileUploadResponse(url: target, status: 201, receivedBytes: 0, etag: "\"created\"")
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    guard request.url == target else { throw CloudError.invalidResponse }
    readback = request
    methods.append("GET")
    try await validate(
      FileDownloadMetadata(
        url: target, status: 200,
        headers: ["ETag": "\"created\"", "Content-Length": String(bytes.count)]))
    var contents = bytes
    if scenario == .badReadback { contents[contents.count - 1] ^= 1 }
    try await consume(contents.prefix(12))
    try await consume(contents.dropFirst(12))
  }

  static func row(_ url: URL, id: String, folder: Bool, size: Int = 0) -> String {
    """
    <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype><oc:fileid>\(id)</oc:fileid>
    <d:getcontentlength>\(size)</d:getcontentlength><d:getetag>"created"</d:getetag>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  static func listing(at url: URL, id: String, children: [String]) -> HTTPResponse {
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
      \(row(url, id: id, folder: true))\(children.joined())</d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(xml.utf8), url: url)
  }
}
