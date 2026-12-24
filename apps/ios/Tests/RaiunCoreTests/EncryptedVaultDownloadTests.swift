import Foundation
import Synchronization
import XCTest

@testable import RaiunCore

final class EncryptedVaultDownloadTests: XCTestCase {
  private let account = EncryptedSpaceFixtures.account
  private let credential = FileVersionsFixtures.credential
  private let root = EncryptedSpaceFixtures.root
  private let epoch = UUID()
  private let etag = #""reviewed""#
  private var url: URL { root.appendingPathComponent(String(repeating: "a", count: 26)) }

  func testStagesLargerCiphertextUsingTwoCompleteListingsAndOneConditionalGet() async throws {
    let length = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: 330_001)
    let response = listing(size: length)
    let (offer, row) = try await reviewed(response)
    XCTAssertNil(row.file)
    XCTAssertEqual(offer.plaintextBytes, 330_001)
    let data = ciphertext(size: Int(length))
    let chunks =
      [Data(data.prefix(5))]
      + stride(from: 5, to: data.count, by: 65_536).map {
        data.subdata(in: $0..<min(data.count, $0 + 65_536))
      }
    let transport = DownloadScript(metadata: metadata(size: length), chunks: chunks)
    let listings = SearchFixtureTransport([response, response])
    let target = try stagingFile()
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    try await receive(offer, to: target, listings, download: transport)
    XCTAssertEqual(try Data(contentsOf: target), data)
    XCTAssertEqual(try names(in: target), [target.lastPathComponent])
    let request = await transport.request
    XCTAssertEqual(request?.url, url)
    XCTAssertEqual(request?.httpMethod, "GET")
    XCTAssertEqual(request?.value(forHTTPHeaderField: "If-Match"), etag)
    XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), try credential.header())
    XCTAssertNil(request?.value(forHTTPHeaderField: "Range"))
    let probes = await listings.recorded()
    XCTAssertEqual(probes.map(\.url), [root, root])
    XCTAssertEqual(probes.map { $0.value(forHTTPHeaderField: "Depth") }, ["1", "1"])
  }

  func testAdmitsLargeMetadataAndRefusesInvalidFramingWeakVersionAndStaleEpoch() async throws {
    let directory = try await parent()
    for size in [536_870_913, RcloneCryptFileFraming.maximumFilePlaintextSize] {
      let framed = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: size)
      let row = try await entry(listing(size: framed), parent: directory)
      XCTAssertNil(row.onlineMediaFile(named: "large.jpg"))
      let source = try XCTUnwrap(row.onlineTransfer)
      let copy = try EncryptedVaultCopy(
        original: source, label: "large.jpg", from: directory,
        to: directory, account: account, sessionEpoch: epoch, operationID: UUID())
      XCTAssertEqual(copy.original.plaintextBytes, size)
      XCTAssertEqual(
        try EncryptedVaultDownload(entry: row, in: directory, sessionEpoch: epoch).plaintextBytes,
        size)
      XCTAssertThrowsError(
        try EncryptedVaultDownload(entry: row, in: directory, sessionEpoch: UUID()))
    }
    for response in [
      listing(size: 48), listing(size: 32), listing(size: 49, tag: #"W/"weak""#),
    ] {
      let row = try await entry(response, parent: directory)
      XCTAssertThrowsError(
        try EncryptedVaultDownload(entry: row, in: directory, sessionEpoch: epoch))
    }
  }

  func testInsufficientStorageStopsBeforeGetAndKeepsAnExistingCheckpoint() async throws {
    let response = listing(size: Int64.max)
    let (offer, _) = try await reviewed(response)
    let target = try stagingFile()
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    let transfer = DownloadScript(metadata: metadata(size: Int64.max), chunks: [])
    do {
      try await receive(offer, to: target, SearchFixtureTransport([response]), download: transfer)
      XCTFail("Storage that cannot hold the download was used")
    } catch let error as FileDownloadError {
      XCTAssertEqual(error, .localStorage)
    }
    let request = await transfer.request
    XCTAssertNil(request)
    XCTAssertEqual(try names(in: target), [])

    let checkpoint = target.deletingLastPathComponent().appendingPathComponent("checkpoint")
    let partial = Data(ciphertext(size: 49).prefix(33))
    try partial.write(to: checkpoint)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: checkpoint.path)
    #if os(iOS)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: checkpoint.path)
    #endif
    do {
      try await receive(
        offer, to: target, SearchFixtureTransport([response]), checkpoint: checkpoint,
        download: transfer)
      XCTFail("Storage that cannot hold the rest of the download was used")
    } catch let error as FileDownloadError {
      XCTAssertEqual(error, .localStorage)
    }
    let retry = await transfer.request
    XCTAssertNil(retry)
    XCTAssertEqual(try names(in: target), [checkpoint.lastPathComponent])
    XCTAssertEqual(try Data(contentsOf: checkpoint), partial)
  }

  func testIncompleteListingOrIdentityReplacementDiscardsStage() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let target = try stagingFile()
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    let partial = listing(size: 49, link: "</next>; rel=next")
    for (responses, shouldGet) in [
      ([partial], false), ([complete, listing(size: 49, id: "replacement")], true),
      ([complete, listing(size: 49, tag: #""later""#)], true), ([complete, partial], true),
    ] {
      let transfer = DownloadScript(metadata: metadata(), chunks: [ciphertext(size: 49)])
      do {
        try await receive(offer, to: target, SearchFixtureTransport(responses), download: transfer)
        XCTFail("A changed or incomplete listing must refuse the stage")
      } catch { XCTAssertTrue(error is FileDownloadError || error is CloudError) }
      let sent = await transfer.request
      XCTAssertEqual(sent != nil, shouldGet)
      XCTAssertEqual(try names(in: target), [])
    }
  }

  func testRedirectBadMetadataAndBadBodyDoNotLeaveAStage() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let target = try stagingFile()
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    for (response, body) in [
      (metadata(status: 302), ciphertext(size: 49)),
      (metadata(location: url.appendingPathComponent("outside")), ciphertext(size: 49)),
      (metadata(size: 48), ciphertext(size: 49)),
      (metadata(extra: ["Content-Encoding": "gzip"]), ciphertext(size: 49)),
      (metadata(extra: ["Content-Range": "bytes 0-48/49"]), ciphertext(size: 49)),
      (metadata(extra: ["etag": etag]), ciphertext(size: 49)),
      (metadata(), ciphertext(size: 48)), (metadata(), ciphertext(size: 50)),
      (metadata(), Data(repeating: 0, count: 49)),
    ] {
      do {
        try await receive(
          offer, to: target, SearchFixtureTransport([complete]),
          download: DownloadScript(metadata: response, chunks: [body]))
        XCTFail("Invalid content must refuse the stage")
      } catch { XCTAssertTrue(error is FileDownloadError || error is CloudError) }
      XCTAssertEqual(try names(in: target), [])
    }
  }

  func testRacingDestinationAndRevocationLeaveUnrelatedContentAlone() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let target = try stagingFile()
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    let unrelated = Data("unrelated fixture".utf8)
    let occupied = DownloadScript(metadata: metadata(), chunks: [ciphertext(size: 49)]) {
      try unrelated.write(to: target, options: [.withoutOverwriting])
    }
    do {
      try await receive(
        offer, to: target, SearchFixtureTransport([complete, complete]), download: occupied)
      XCTFail("A racing destination must not be replaced")
    } catch { XCTAssertEqual(error as? FileDownloadError, .destinationExists) }
    XCTAssertEqual(try Data(contentsOf: target), unrelated)
    XCTAssertEqual(try names(in: target), [target.lastPathComponent])
    try FileManager.default.removeItem(at: target)
    let admission = DownloadAdmission()
    let revoked = DownloadScript(metadata: metadata(), chunks: [ciphertext(size: 49)]) {
      await admission.revoke()
    }
    do {
      try await receive(
        offer, to: target, SearchFixtureTransport([complete, complete]), download: revoked,
        requireSession: { try await admission.check() })
      XCTFail("A revoked session must not leave a finished ciphertext stage")
    } catch is CancellationError {}
    XCTAssertEqual(try names(in: target), [])
  }

  func testInterruptedVersionResumesOnlyAnExactTailOrRestartsOnFullResponse() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let body = ciphertext(size: 49)
    let target = try stagingFile()
    let checkpoint = target.deletingLastPathComponent().appendingPathComponent("checkpoint")
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    for fallback in [false, true] {
      let interruption = DownloadScript(metadata: metadata(), chunks: [Data(body.prefix(33))]) {
        throw URLError(.networkConnectionLost)
      }
      do {
        try await receive(
          offer, to: target, SearchFixtureTransport([complete]),
          checkpoint: checkpoint, download: interruption)
        XCTFail("The scripted interruption should stop the first read")
      } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
      XCTAssertEqual(try Data(contentsOf: checkpoint), body.prefix(33))
      XCTAssertEqual(try names(in: target), [checkpoint.lastPathComponent])
      let updates = DownloadProgressProbe()
      let request = DownloadScript(
        metadata: fallback
          ? metadata()
          : metadata(size: 16, status: 206, extra: ["Content-Range": "bytes 33-48/49"]),
        chunks: [fallback ? body : Data(body.dropFirst(33))])
      try await receive(
        offer, to: target, SearchFixtureTransport([complete, complete]), checkpoint: checkpoint,
        download: request, progress: { await updates.record($0, $1) })
      let samples = await updates.samples
      XCTAssertEqual(samples, [[fallback ? 0 : 33, 49], [49, 49]])
      let headers = await request.request
      XCTAssertEqual(headers?.value(forHTTPHeaderField: "Range"), "bytes=33-")
      XCTAssertEqual(headers?.value(forHTTPHeaderField: "If-Match"), etag)
      XCTAssertEqual(try Data(contentsOf: target), body)
      XCTAssertEqual(try names(in: target), [target.lastPathComponent])
      try FileManager.default.removeItem(at: target)
    }
  }

  func testFullResponseWithInsufficientSpaceKeepsTheExistingPrefixForAnExactTail() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let body = ciphertext(size: 49)
    let target = try stagingFile()
    let checkpoint = target.deletingLastPathComponent().appendingPathComponent("checkpoint")
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    let prefix = Data(body.prefix(33))
    let interruption = DownloadScript(metadata: metadata(), chunks: [prefix]) {
      throw URLError(.networkConnectionLost)
    }
    do {
      try await receive(
        offer, to: target, SearchFixtureTransport([complete]), checkpoint: checkpoint,
        download: interruption)
      XCTFail("The first download should leave a resumable prefix")
    } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }

    let checks = Mutex([Int64]())
    let fallback = DownloadScript(metadata: metadata(), chunks: [Data(repeating: 0, count: 49)])
    do {
      try await receive(
        offer, to: target, SearchFixtureTransport([complete]), checkpoint: checkpoint,
        download: fallback,
        requireSpace: { bytes, _ in
          let retry = checks.withLock {
            $0.append(bytes)
            return $0.count == 2
          }
          if retry { throw FileDownloadError.localStorage }
        })
      XCTFail("The storage recheck should stop before the fallback body")
    } catch { XCTAssertEqual(error as? FileDownloadError, .localStorage) }
    XCTAssertEqual(checks.withLock { $0 }, [16, 16])
    let fallbackRequest = await fallback.request
    XCTAssertEqual(fallbackRequest?.value(forHTTPHeaderField: "Range"), "bytes=33-")
    XCTAssertEqual(try names(in: target), [checkpoint.lastPathComponent])
    XCTAssertEqual(try Data(contentsOf: checkpoint), prefix)

    let tail = DownloadScript(
      metadata: metadata(size: 16, status: 206, extra: ["Content-Range": "bytes 33-48/49"]),
      chunks: [Data(body.dropFirst(33))])
    try await receive(
      offer, to: target, SearchFixtureTransport([complete, complete]), checkpoint: checkpoint,
      download: tail)
    let tailRequest = await tail.request
    XCTAssertEqual(tailRequest?.value(forHTTPHeaderField: "Range"), "bytes=33-")
    XCTAssertEqual(try Data(contentsOf: target), body)
    XCTAssertEqual(try names(in: target), [target.lastPathComponent])
  }

  func testInvalidShortHeaderIsNeverKeptAsAnInterruptedCheckpoint() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let target = try stagingFile()
    let checkpoint = target.deletingLastPathComponent().appendingPathComponent("checkpoint")
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    let interruption = DownloadScript(metadata: metadata(), chunks: [Data([82, 67, 0])]) {
      throw URLError(.networkConnectionLost)
    }
    do {
      try await receive(
        offer, to: target, SearchFixtureTransport([complete]), checkpoint: checkpoint,
        download: interruption)
      XCTFail("An invalid prefix must stop download before checkpointing")
    } catch { XCTAssertEqual(error as? FileDownloadError, .invalidResponse) }
    XCTAssertEqual(try names(in: target), [])
  }

  func testWrongTailOrWrongVersionCannotBeAppended() async throws {
    let complete = listing(size: 49)
    let (offer, _) = try await reviewed(complete)
    let body = ciphertext(size: 49)
    let target = try stagingFile()
    let checkpoint = target.deletingLastPathComponent().appendingPathComponent("checkpoint")
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    for wrong in [
      ["Content-Range": "bytes 32-48/49"],
      ["Content-Range": "bytes 33-48/50"],
      ["Content-Range": "bytes 33-48/49", "ETag": #""newer""#],
      ["Content-Range": "bytes 33-48/49", "Content-Encoding": "gzip"],
    ] {
      let interruption = DownloadScript(metadata: metadata(), chunks: [Data(body.prefix(33))]) {
        throw CancellationError()
      }
      do {
        try await receive(
          offer, to: target, SearchFixtureTransport([complete]), checkpoint: checkpoint,
          download: interruption)
        XCTFail("The scripted interruption should stop the first read")
      } catch is CancellationError {}
      let invalid = DownloadScript(
        metadata: metadata(size: 16, status: 206, extra: wrong), chunks: [Data(body.dropFirst(33))])
      do {
        try await receive(
          offer, to: target, SearchFixtureTransport([complete]), checkpoint: checkpoint,
          download: invalid)
        XCTFail("An unproved remainder must not be appended")
      } catch { XCTAssertTrue(error is FileDownloadError) }
      XCTAssertEqual(try names(in: target), [])
    }
  }

  func testCheckpointKeyIsBoundToProofAndVersionAndSurvivesNextUnlock() async throws {
    let directory = try await parent()
    let (original, _) = try await reviewed(listing(size: 49))
    let newEpoch = UUID()
    let fresh = try await entry(listing(size: 49), parent: directory, epoch: newEpoch)
    let reopened = try EncryptedVaultDownload(entry: fresh, in: directory, sessionEpoch: newEpoch)
    let (changed, _) = try await reviewed(listing(size: 49, tag: #""next""#))
    let proof = Data("fixture-proof".utf8)
    let key = try original.checkpointKey(proof: proof)
    XCTAssertEqual(key.count, 64)
    XCTAssertTrue(key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
    XCTAssertEqual(try reopened.checkpointKey(proof: proof), key)
    XCTAssertNotEqual(try changed.checkpointKey(proof: proof), key)
    XCTAssertNotEqual(try original.checkpointKey(proof: Data("another-proof".utf8)), key)
    XCTAssertThrowsError(try original.checkpointKey(proof: Data()))
  }

  private func receive(
    _ offer: EncryptedVaultDownload, to file: URL, _ listings: SearchFixtureTransport,
    checkpoint: URL? = nil,
    download: DownloadScript,
    requireSpace: @escaping @Sendable (Int64, URL) throws -> Void =
      VaultTransferStorage.requireSpace(for:in:),
    progress: @escaping @Sendable (Int64, Int64) async throws -> Void = { _, _ in },
    requireSession: @escaping @Sendable () async throws -> Void = {}
  ) async throws {
    try await offer.receive(
      to: file, checkpoint: checkpoint, account: account, credential: credential,
      listing: EncryptedSpaceDirectoryClient(account: account, transport: listings),
      download: download, requireSpace: requireSpace, progress: progress,
      requireSession: requireSession)
  }

  private func parent() async throws -> EncryptedDirectory {
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: credential)
    return EncryptedDirectory(root: proof)
  }

  private func reviewed(_ response: HTTPResponse) async throws -> (
    EncryptedVaultDownload, EncryptedDirectoryEntry
  ) {
    let directory = try await parent()
    let row = try await entry(response, parent: directory)
    return (try EncryptedVaultDownload(entry: row, in: directory, sessionEpoch: epoch), row)
  }

  private func entry(
    _ response: HTTPResponse, parent: EncryptedDirectory, epoch: UUID? = nil
  ) async throws -> EncryptedDirectoryEntry {
    let rows = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([response])
    ).children(
      of: parent, credential: credential, sessionEpoch: epoch ?? self.epoch,
      requireCompleteResponse: true,
      requireSession: {})
    return try XCTUnwrap(rows.first)
  }

  private func listing(
    size: Int64, id: String = "fixture-id", tag: String? = nil, link: String? = nil
  ) -> HTTPResponse {
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
        <d:response><d:href>\(root.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>root</oc:fileid><d:resourcetype><d:collection/></d:resourcetype>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>\(id)</oc:fileid><d:resourcetype/><d:getcontentlength>\(size)</d:getcontentlength>
          <d:getetag>\(FileVersionsFixtures.escape(tag ?? etag))</d:getetag>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      </d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(xml.utf8), url: root, link: link)
  }

  private func metadata(
    size: Int64 = 49, status: Int = 200, location: URL? = nil, extra: [String: String] = [:]
  ) -> FileDownloadMetadata {
    FileDownloadMetadata(
      url: location ?? url, status: status,
      headers: ["ETag": etag, "Content-Length": String(size)].merging(extra) { _, later in later })
  }

  private func ciphertext(size: Int) -> Data {
    let framing = Data([82, 67, 76, 79, 78, 69, 0, 0])
    return framing + Data(repeating: 31, count: size - framing.count)
  }

  private func stagingFile() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    #if os(iOS)
      attributes[.protectionKey] = FileProtectionType.complete
    #endif
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: attributes)
    return directory.appendingPathComponent("ciphertext", isDirectory: false)
  }

  private func names(in file: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
  }
}

private actor DownloadScript: FileDownloadTransport {
  let metadata: FileDownloadMetadata
  let chunks: [Data]
  let afterBody: @Sendable () async throws -> Void
  private(set) var request: URLRequest?

  init(
    metadata: FileDownloadMetadata, chunks: [Data],
    afterBody: @escaping @Sendable () async throws -> Void = {}
  ) {
    self.metadata = metadata
    self.chunks = chunks
    self.afterBody = afterBody
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    self.request = request
    try await validate(metadata)
    for chunk in chunks { try await consume(chunk) }
    try await afterBody()
  }
}

private actor DownloadAdmission {
  private var current = true

  func revoke() { current = false }

  func check() throws {
    guard current else { throw CancellationError() }
  }
}

private actor DownloadProgressProbe {
  private(set) var samples: [[Int64]] = []
  func record(_ read: Int64, _ total: Int64) { samples.append([read, total]) }
}
