import CryptoKit
import Foundation
import XCTest

@testable import RaiunCore

private actor VaultWriteTransport: HTTPTransport, FileDownloadTransport {
  enum Scenario {
    case success, rejected, lostReply, wrongReadback, changedIdentity, partialParent
    case revokedBeforeSend, revokedAfterSend
  }
  let root: URL
  let target: URL
  let original: Data
  let replacement: Data
  let scenario: Scenario
  private var submitted = false
  private var revoked = false
  private(set) var requests: [URLRequest] = []

  init(root: URL, target: URL, original: Data, replacement: Data, scenario: Scenario) {
    self.root = root
    self.target = target
    self.original = original
    self.replacement = replacement
    self.scenario = scenario
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    if request.httpMethod == "PUT" {
      submitted = true
      if scenario == .revokedAfterSend { revoked = true }
      if scenario == .lostReply { throw CloudError.network }
      return HTTPResponse(
        status: scenario == .rejected ? 412 : 204, body: Data(), url: target, etag: "\"v2\"")
    }
    let id = submitted && scenario == .changedIdentity ? "other" : "file-id"
    let size = submitted ? replacement.count : original.count
    let tag = submitted ? "\"v2\"" : "\"v1\""
    func row(_ url: URL, id: String, folder: Bool) -> String {
      """
      <d:response><d:href>\(FileVersionsFixtures.escape(url.absoluteString))</d:href>
      <d:propstat><d:prop><oc:fileid>\(id)</oc:fileid>
      <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
      <d:getcontentlength>\(size)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
      <v:integrity-id></v:integrity-id></d:prop>
      <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
    }
    let listing = EncryptedSpaceFixtures.response(
      """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(row(root, id: "root", folder: true))\(row(target, id: id, folder: false))
      </d:multistatus>
      """)
    return HTTPResponse(
      status: listing.status, body: listing.body, url: root,
      link: scenario == .partialParent ? "<next>; rel=next" : nil)
  }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    requests.append(request)
    let bytes = submitted ? (scenario == .wrongReadback ? original : replacement) : original
    let tag = submitted ? "\"v2\"" : "\"v1\""
    try await validate(
      FileDownloadMetadata(
        url: target, status: 200, headers: ["ETag": tag, "Content-Length": String(bytes.count)]))
    try await consume(bytes)
    if scenario == .revokedBeforeSend { revoked = true }
  }

  func requireCurrent() throws {
    if revoked { throw CancellationError() }
  }

  func methods() -> [String?] { requests.map(\.httpMethod) }
  func put() -> URLRequest? { requests.first { $0.httpMethod == "PUT" } }
}

final class EncryptedFileWriteTests: XCTestCase {
  private let original = Data(
    base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")!
  private var replacement: Data {
    var bytes = original
    bytes[bytes.count - 1] ^= 1
    return bytes
  }

  private func fixture(_ scenario: VaultWriteTransport.Scenario) async throws
    -> (EncryptedFile, EncryptedDirectory, UUID, VaultWriteTransport)
  {
    let account = EncryptedSpaceFixtures.account
    let credential = FileVersionsFixtures.credential
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: credential)
    let directory = EncryptedDirectory(root: proof)
    let target = EncryptedSpaceFixtures.root.appendingPathComponent(
      String(repeating: "b", count: 26), isDirectory: false)
    let transport = VaultWriteTransport(
      root: EncryptedSpaceFixtures.root, target: target, original: original,
      replacement: replacement, scenario: scenario)
    let epoch = UUID()
    let rows = try await EncryptedSpaceDirectoryClient(account: account, transport: transport)
      .children(of: directory, credential: credential, sessionEpoch: epoch, requireSession: {})
    return (try XCTUnwrap(rows.first?.file), directory, epoch, transport)
  }

  private func write(
    _ file: EncryptedFile, directory: EncryptedDirectory, epoch: UUID,
    transport: VaultWriteTransport, digest: Data
  ) async throws {
    try await EncryptedFileWriteClient(
      account: EncryptedSpaceFixtures.account, transport: transport, downloader: transport
    ).replace(
      file, in: directory, sessionEpoch: epoch, expectedOriginalDigest: digest,
      ciphertext: replacement, credential: FileVersionsFixtures.credential,
      requireSession: { try await transport.requireCurrent() })
  }

  func testConditionalReplacementChecksOriginalAndReadback() async throws {
    let (file, directory, epoch, transport) = try await fixture(.success)
    try await write(
      file, directory: directory, epoch: epoch, transport: transport,
      digest: Data(SHA256.hash(data: original)))
    let methods = await transport.methods()
    XCTAssertEqual(methods, ["PROPFIND", "PROPFIND", "GET", "PUT", "PROPFIND", "GET"])
    let recorded = await transport.put()
    let request = try XCTUnwrap(recorded)
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
    XCTAssertEqual(request.httpBody, replacement)
  }

  func testOriginalDigestMismatchNeverWrites() async throws {
    let (file, directory, epoch, transport) = try await fixture(.success)
    do {
      try await write(
        file, directory: directory, epoch: epoch, transport: transport,
        digest: Data(repeating: 0, count: 32))
      XCTFail("Changed original was accepted")
    } catch { XCTAssertEqual(error as? EncryptedFileWriteError, .staleFile) }
    let methods = await transport.methods()
    XCTAssertFalse(methods.contains("PUT"))
  }

  func testPartialDirectoryCannotAuthorizeReplacement() async throws {
    let (file, directory, epoch, transport) = try await fixture(.partialParent)
    do {
      try await write(
        file, directory: directory, epoch: epoch, transport: transport,
        digest: Data(SHA256.hash(data: original)))
      XCTFail("Partial inventory was accepted")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
    let methods = await transport.methods()
    XCTAssertFalse(methods.contains("PUT"))
  }

  func testRevokingVaultBeforeAndAfterSubmissionStopsReplacement() async throws {
    for scenario in [VaultWriteTransport.Scenario.revokedBeforeSend, .revokedAfterSend] {
      let (file, directory, epoch, transport) = try await fixture(scenario)
      do {
        try await write(
          file, directory: directory, epoch: epoch, transport: transport,
          digest: Data(SHA256.hash(data: original)))
        XCTFail("Revoked caller completed replacement")
      } catch {
        if scenario == .revokedBeforeSend {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? EncryptedFileWriteError, .outcomeUncertain)
        }
      }
      let methods = await transport.methods()
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, scenario == .revokedAfterSend ? 1 : 0)
      XCTAssertEqual(methods.filter { $0 == "GET" }.count, 1)
    }
  }

  func testRejectedAndUncertainWritesAreNeverRetried() async throws {
    for scenario in [
      VaultWriteTransport.Scenario.rejected, .lostReply, .wrongReadback, .changedIdentity,
    ] {
      let (file, directory, epoch, transport) = try await fixture(scenario)
      do {
        try await write(
          file, directory: directory, epoch: epoch, transport: transport,
          digest: Data(SHA256.hash(data: original)))
        XCTFail("Unsafe outcome was accepted")
      } catch {
        XCTAssertEqual(
          error as? EncryptedFileWriteError,
          scenario == .rejected ? .rejected(412) : .outcomeUncertain)
      }
      let methods = await transport.methods()
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
    }
  }
}
