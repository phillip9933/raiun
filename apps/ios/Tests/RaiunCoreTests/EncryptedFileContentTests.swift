import Foundation
import XCTest

@testable import RaiunCore

final class EncryptedFileContentTests: XCTestCase {
  private let epoch = UUID()
  private let credential = FileVersionsFixtures.credential
  private let fileURL = EncryptedSpaceFixtures.root.appendingPathComponent(
    "9cmn80lns8obm4t3koceogil20", isDirectory: false)
  // The pinned OpenCloud Web fixture web-1.bin with one encrypted byte.
  private let ciphertext = Data(
    base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")!

  func testCompleteBodyUsesDirectConditionalRequestAndReturnsListedPlaintextLength() async throws {
    let file = try await listedFile()
    let transport = EncryptedContentTransport(
      metadata: response(), chunks: [Data(ciphertext.prefix(32)), Data(ciphertext.dropFirst(32))])
    let result = try await read(file, transport: transport)
    XCTAssertEqual(file.id, Data("file-id".utf8))
    XCTAssertEqual(result.bytes, ciphertext)
    XCTAssertEqual(result.expectedPlaintextBytes, 1)
    let effects = await transport.effects()
    let request = try XCTUnwrap(effects.0)
    XCTAssertEqual(request.url?.absoluteString, fileURL.absoluteString)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), try credential.header())
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertNil(request.value(forHTTPHeaderField: "Range"))
    XCTAssertNil(request.httpBody)
    XCTAssertEqual(effects.1, 2)
  }

  func testListingMintsHandlesOnlyForDirectFilesWithAnEpochAndBoundedStrongVersion() async throws {
    let unversioned = try await listFile(etag: nil)
    let weak = try await listFile(etag: "W/\"v1\"")
    let oversized = try await listFile(length: 131_137)
    let empty = try await listFile(length: 32)
    let incompleteTag = try await listFile(length: 48)
    let folderAlias = try await listFile(
      url: URL(string: fileURL.absoluteString + "/")!)
    let unscoped = try await listFile(bindEpoch: false)
    let upperBound = try await listFile(length: 131_136)
    for entry in [unversioned, weak, oversized, empty, incompleteTag, folderAlias, unscoped] {
      XCTAssertNil(entry.file)
    }
    XCTAssertNotNil(upperBound.file)
  }

  func testMismatchedAccountVaultAndEpochCannotStartTransport() async throws {
    let file = try await listedFile()
    let current = EncryptedSpaceFixtures.locator()
    let account = EncryptedSpaceFixtures.account
    let otherAccount = CloudAccount(id: "other", server: account.server, displayName: "Other")
    let otherVault = EncryptedSpaceFixtures.locator(id: "other-vault")
    let otherRoot = EncryptedSpaceFixtures.locator(rootID: "other-root")
    for (admittedAccount, locator, sessionEpoch) in [
      (otherAccount, current, epoch), (account, otherVault, epoch), (account, otherRoot, epoch),
      (account, current, UUID()),
    ] {
      let transport = EncryptedContentTransport(metadata: response(), chunks: [ciphertext])
      do {
        _ = try await EncryptedFileContentClient(account: admittedAccount, transport: transport)
          .read(file, in: locator, sessionEpoch: sessionEpoch, credential: credential) {}
        XCTFail("Mismatched vault scope started a content read")
      } catch { XCTAssertEqual(error as? EncryptedSpaceProofError, .staleLocator) }
      let effects = await transport.effects()
      XCTAssertNil(effects.0)
    }
  }

  func testRejectsUnsafeResponseMetadataBeforeBytesAreConsumed() async throws {
    let file = try await listedFile()
    let hostAlias = URL(string: "https://other.example.test" + fileURL.path)!
    let cases = [
      response(status: 302), response(status: 206), response(status: 412),
      response(url: hostAlias), response(url: URL(string: fileURL.absoluteString + "?q=1")!),
      response(headers: [:]), response(headers: ["ETag": "W/\"v1\""]),
      response(headers: ["ETag": "\"v2\""]),
      response(headers: ["ETag": "\"v1\"", "etag": "\"v1\""]),
      response(headers: ["ETag": "\"v1\"", "Content-Range": "bytes 0-48/49"]),
      response(headers: ["ETag": "\"v1\"", "Content-Encoding": "gzip"]),
      response(headers: ["ETag": "\"v1\"", "Content-Length": "48"]),
    ]
    for metadata in cases {
      let transport = EncryptedContentTransport(metadata: metadata, chunks: [ciphertext])
      do {
        _ = try await read(file, transport: transport)
        XCTFail("Invalid response metadata exposed ciphertext")
      } catch { XCTAssertTrue(error is FileDownloadError || error is CloudError) }
      let effects = await transport.effects()
      XCTAssertNotNil(effects.0)
      XCTAssertEqual(effects.1, 0)
    }
  }

  func testRejectsShortOrExcessBodyAndInvalidRcloneHeader() async throws {
    let file = try await listedFile()
    for (body, failure) in [
      (Data(ciphertext.dropLast()), FileDownloadError.sizeMismatch),
      (ciphertext + Data([0]), FileDownloadError.sizeMismatch),
      (Data(repeating: 0, count: ciphertext.count), FileDownloadError.invalidResponse),
    ] {
      let transport = EncryptedContentTransport(metadata: response(), chunks: [body])
      do {
        _ = try await read(file, transport: transport)
        XCTFail("Invalid body was returned")
      } catch { XCTAssertEqual(error as? FileDownloadError, failure) }
    }
  }

  func testRevocationRefusesRequestAndDiscardsACompletedBody() async throws {
    let file = try await listedFile()
    let session = EncryptedContentAdmission()
    let completed = EncryptedContentTransport(metadata: response(), chunks: [ciphertext]) {
      await session.revoke()
    }
    do {
      _ = try await read(file, transport: completed) { try await session.require() }
      XCTFail("A revoked session returned a completed body")
    } catch { XCTAssertTrue(error is CancellationError) }
    let finishedEffects = await completed.effects()
    XCTAssertEqual(finishedEffects.1, 1)
    let refused = EncryptedContentTransport(metadata: response(), chunks: [ciphertext])
    do {
      _ = try await read(file, transport: refused) { try await session.require() }
      XCTFail("A revoked session sent a request")
    } catch { XCTAssertTrue(error is CancellationError) }
    let refusedEffects = await refused.effects()
    XCTAssertNil(refusedEffects.0)
  }

  private func response(
    status: Int = 200, url: URL? = nil, headers: [String: String] = ["ETag": "\"v1\""]
  ) -> FileDownloadMetadata {
    FileDownloadMetadata(url: url ?? fileURL, status: status, headers: headers)
  }

  private func read(
    _ file: EncryptedFile, transport: EncryptedContentTransport,
    require: @Sendable () async throws -> Void = {}
  ) async throws -> EncryptedFileCiphertext {
    let client = EncryptedFileContentClient(
      account: EncryptedSpaceFixtures.account, transport: transport)
    return try await client.read(
      file, in: EncryptedSpaceFixtures.locator(), sessionEpoch: epoch,
      credential: credential, requireSession: require)
  }

  private func listedFile() async throws -> EncryptedFile {
    let row = try await listFile()
    return try XCTUnwrap(row.file)
  }

  private func listFile(
    length: Int = 49, etag: String? = "\"v1\"", url: URL? = nil, bindEpoch: Bool = true
  ) async throws -> EncryptedDirectoryEntry {
    let locator = EncryptedSpaceFixtures.locator()
    let proof = try await EncryptedSpaceRootProofClient(
      account: EncryptedSpaceFixtures.account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: locator, credential: credential)
    let root = EncryptedSpaceFixtures.root
    let file = url ?? fileURL
    let etagProperty =
      etag.map { "<d:getetag>\(FileVersionsFixtures.escape($0))</d:getetag>" } ?? ""
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
        <d:response><d:href>\(root.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>root</oc:fileid><d:resourcetype><d:collection/></d:resourcetype>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        <d:response><d:href>\(file.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>file-id</oc:fileid><d:resourcetype/>
          <d:getcontentlength>\(length)</d:getcontentlength>\(etagProperty)
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      </d:multistatus>
      """
    let client = EncryptedSpaceDirectoryClient(
      account: EncryptedSpaceFixtures.account,
      transport: SearchFixtureTransport([EncryptedSpaceFixtures.response(xml)]))
    let entries = try await client.children(
      of: EncryptedDirectory(root: proof), credential: credential,
      sessionEpoch: bindEpoch ? epoch : nil, requireSession: {})
    return try XCTUnwrap(entries.first)
  }
}

private actor EncryptedContentTransport: FileDownloadTransport {
  private let metadata: FileDownloadMetadata
  private let chunks: [Data]
  private let afterBody: @Sendable () async -> Void
  private var request: URLRequest?
  private var delivered = 0

  init(
    metadata: FileDownloadMetadata, chunks: [Data],
    afterBody: @escaping @Sendable () async -> Void = {}
  ) {
    self.metadata = metadata
    self.chunks = chunks
    self.afterBody = afterBody
  }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    self.request = request
    try await validate(metadata)
    for chunk in chunks {
      delivered += 1
      try await consume(chunk)
    }
    await afterBody()
  }

  func effects() -> (URLRequest?, Int) { (request, delivered) }
}

private actor EncryptedContentAdmission {
  private var active = true
  func revoke() { active = false }
  func require() throws { if !active { throw CancellationError() } }
}
