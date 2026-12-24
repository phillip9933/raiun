import CryptoKit
import Foundation
import XCTest

@testable import RaiunCore

final class FolderSyncTransportTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private let root = URL(string: "https://cloud.example.test/dav/spaces/personal")!
  private let source = URL(string: "https://cloud.example.test/dav/spaces/personal/note.txt")!
  private let etag = #""reviewed""#
  private let credential = AccessCredential.bearer("synthetic-token")

  func testRoundTripStreamsPastTheByteAPILimit() async throws {
    let size = 16 * 1_024 * 1_024 + 19
    let expectedHash = "e0cc40383b1679b10fba78fc133fb2755cf071845ad24f4412696f86e785513f"
    let transport = SyncStreamingFixture(
      download: metadata(size: size), downloadBytes: size,
      acknowledgement: .init(url: source, status: 201, receivedBytes: 0, etag: #""created""#))
    let client = client(transport)
    let stage = try await receive(using: client, size: size, transport: transport)
    let fingerprint = try stage.fingerprint()
    XCTAssertEqual(stage.size, Int64(size))
    XCTAssertEqual(fingerprint.sha256, expectedHash)
    let downloads = await transport.downloads
    let read = try XCTUnwrap(downloads.first)
    XCTAssertEqual(downloads.count, 1)
    XCTAssertEqual(read.url, source)
    XCTAssertEqual(read.value(forHTTPHeaderField: "If-Match"), etag)
    XCTAssertEqual(read.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertNil(read.value(forHTTPHeaderField: "Range"))
    let deliveredChunks = await transport.deliveredChunks
    XCTAssertEqual(deliveredChunks, 257)

    let result = try await send(
      using: client, stage: stage, condition: .createOnly, expected: [201], transport: transport)
    XCTAssertEqual(result.status, 201)
    XCTAssertEqual(result.etag, #""created""#)
    let uploads = await transport.uploads
    let upload = try XCTUnwrap(uploads.first)
    XCTAssertEqual(uploads.count, 1)
    XCTAssertEqual(upload.request.url, source)
    XCTAssertEqual(upload.request.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(upload.request.value(forHTTPHeaderField: "If-Match"))
    XCTAssertNil(upload.request.httpBody)
    XCTAssertNil(upload.request.httpBodyStream)
    XCTAssertEqual(upload.request.value(forHTTPHeaderField: "Content-Length"), String(size))
    XCTAssertEqual(upload.bytes, Int64(size))
    XCTAssertEqual(upload.sha256, expectedHash)
    XCTAssertEqual(upload.responseLimit, 64 * 1_024)

    XCTAssertTrue(FileManager.default.fileExists(atPath: upload.stageURL.path))
    try stage.discard()
    XCTAssertFalse(FileManager.default.fileExists(atPath: upload.stageURL.path))
  }

  func testExpiredReviewRejectsEmptyAndNonemptyUploadsBeforeSubmission() async throws {
    for length in [0, 12] {
      let transport = SyncStreamingFixture(
        download: metadata(size: length), downloadBytes: length,
        acknowledgement: .init(url: source, status: 204, receivedBytes: 0))
      let client = client(transport)
      let stage = try await receive(using: client, size: length, transport: transport)
      defer { try? stage.discard() }
      for condition in [UploadCondition.createOnly, .replace(expectedETag: etag)] {
        do {
          _ = try await send(
            using: client, stage: stage, condition: condition, expected: [201, 204],
            transport: transport, deadline: .now)
          XCTFail("An expired review sent a request")
        } catch FolderSyncPreview.Failure.stale {}
      }
      let uploads = await transport.uploads
      XCTAssertTrue(uploads.isEmpty)
    }
  }

  func testZeroByteReplacementPreservesIfMatchAndAcceptsEmptyResponse() async throws {
    let transport = SyncStreamingFixture(
      download: metadata(size: 0),
      acknowledgement: .init(url: source, status: 204, receivedBytes: 0))
    let client = client(transport)
    let stage = try await receive(using: client, size: 0, transport: transport)
    let result = try await send(
      using: client, stage: stage, condition: .replace(expectedETag: etag), expected: [200, 204],
      transport: transport)
    XCTAssertEqual(result.status, 204)
    let uploads = await transport.uploads
    let upload = try XCTUnwrap(uploads.first)
    XCTAssertEqual(uploads.count, 1)
    XCTAssertEqual(upload.request.value(forHTTPHeaderField: "If-Match"), etag)
    XCTAssertNil(upload.request.value(forHTTPHeaderField: "If-None-Match"))
    XCTAssertEqual(upload.request.value(forHTTPHeaderField: "Content-Length"), "0")
    XCTAssertEqual(upload.bytes, 0)
    try stage.discard()
  }

  func testDownloadRejectsInvalidMetadataBeforeDeliveringAnyBytes() async throws {
    let responses = [
      metadata(size: 4, status: 206),
      metadata(size: 4, url: root.appendingPathComponent("different.txt")),
      metadata(size: 4, url: URL(string: source.absoluteString + "?preview=1")!),
      metadata(
        size: 4, url: URL(string: "https://other.example.test/dav/spaces/personal/note.txt")!),
      metadata(size: 4, tag: #""replaced""#),
      metadata(size: 4, tag: nil),
      metadata(size: 4, additionalHeaders: ["Content-Encoding": "gzip"]),
      metadata(size: 4, additionalHeaders: ["Content-Range": "bytes 0-3/4"]),
      metadata(size: 5),
    ]
    for response in responses {
      let transport = SyncStreamingFixture(download: response, downloadBytes: 4)
      do {
        _ = try await receive(using: client(transport), size: 4, transport: transport)
        XCTFail("Invalid metadata released a download stage")
      } catch { XCTAssertFalse(error is CancellationError) }
      let requests = await transport.downloads.count
      let delivered = await transport.deliveredChunks
      XCTAssertEqual(requests, 1)
      XCTAssertEqual(delivered, 0)
    }
  }

  func testDownloadRejectsShortOrLongBodyWithMatchingHeaders() async throws {
    for bytes in [3, 5] {
      let transport = SyncStreamingFixture(download: metadata(size: 4), downloadBytes: bytes)
      do {
        _ = try await receive(using: client(transport), size: 4, transport: transport)
        XCTFail("An incorrect byte count released a download stage")
      } catch { XCTAssertEqual(error as? FileDownloadError, .sizeMismatch) }
      let requests = await transport.downloads.count
      XCTAssertEqual(requests, 1)
    }
  }

  func testUploadRejectsInvalidAcknowledgementWithoutRetrying() async throws {
    let stage = try FolderSyncStage(expectedSize: 4)
    try stage.append(Data([1, 2, 3, 4]))
    try stage.seal()
    let acknowledgements: [(FileUploadResponse, any Error)] = [
      (.init(url: source, status: 204, receivedBytes: 0), FileUploadError.invalidResponse),
      (.init(url: source, status: 412, receivedBytes: 0), CloudError.http(412)),
      (
        .init(url: root.appendingPathComponent("different.txt"), status: 201, receivedBytes: 0),
        FileUploadError.invalidResponse
      ),
      (
        .init(url: source, status: 201, receivedBytes: 0, contentRange: "bytes 0-3/4"),
        FileUploadError.invalidResponse
      ),
      (
        .init(url: source, status: 201, receivedBytes: 64 * 1_024 + 1),
        CloudError.responseTooLarge
      ),
    ]
    let initial = try stage.fingerprint()
    for (acknowledgement, expectedError) in acknowledgements {
      let transport = SyncStreamingFixture(acknowledgement: acknowledgement)
      do {
        _ = try await send(
          using: client(transport), stage: stage, condition: .createOnly, expected: [201],
          transport: transport)
        XCTFail("An invalid acknowledgement reported success")
      } catch {
        if let expected = expectedError as? FileUploadError {
          XCTAssertEqual(error as? FileUploadError, expected)
        } else {
          XCTAssertEqual(error as? CloudError, expectedError as? CloudError)
        }
      }
      let count = await transport.uploads.count
      XCTAssertEqual(count, 1)
      XCTAssertEqual(try stage.fingerprint(), initial)
    }
    try stage.discard()
  }

  func testRevokedAdmissionStopsStagingAndRefusesUploadCompletion() async throws {
    let download = SyncStreamingFixture(
      download: metadata(size: 64 * 1_024 + 1), downloadBytes: 64 * 1_024 + 1,
      revokeAfterChunk: 1)
    do {
      _ = try await receive(using: client(download), size: 64 * 1_024 + 1, transport: download)
      XCTFail("A revoked download released a stage")
    } catch { XCTAssertTrue(error is CancellationError) }
    let received = await download.deliveredChunks
    XCTAssertEqual(received, 1)

    let stage = try FolderSyncStage(expectedSize: 4)
    try stage.append(Data([1, 2, 3, 4]))
    try stage.seal()
    for revokeBeforeWrite in [true, false] {
      let upload = SyncStreamingFixture(
        acknowledgement: .init(url: source, status: 201, receivedBytes: 0),
        revokeAfterUpload: !revokeBeforeWrite)
      if revokeBeforeWrite { await upload.revoke() }
      do {
        _ = try await send(
          using: client(upload), stage: stage, condition: .createOnly, expected: [201],
          transport: upload)
        XCTFail("A revoked upload reported success")
      } catch { XCTAssertTrue(error is CancellationError) }
      let writes = await upload.uploads.count
      XCTAssertEqual(writes, revokeBeforeWrite ? 0 : 1)
    }
    try stage.discard()
  }

  func testUploadRechecksAccessAfterVerifyingTheStage() async throws {
    let stage = try FolderSyncStage(expectedSize: 4)
    defer { try? stage.discard() }
    try stage.append(Data([1, 2, 3, 4]))
    try stage.seal()
    let transport = SyncStreamingFixture(
      acknowledgement: .init(url: source, status: 201, receivedBytes: 0),
      revokeAfterFirstCheck: true)
    do {
      _ = try await send(
        using: client(transport), stage: stage, condition: .createOnly, expected: [201],
        transport: transport)
      XCTFail("A revoked stage was sent")
    } catch { XCTAssertTrue(error is CancellationError) }
    let uploads = await transport.uploads
    XCTAssertTrue(uploads.isEmpty)
  }

  private func client(_ fixture: SyncStreamingFixture) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(id: "account", server: server, displayName: "Fixture"),
      transport: fixture)
  }

  private func metadata(
    size: Int, status: Int = 200, url: URL? = nil, tag: String? = #""reviewed""#,
    additionalHeaders: [String: String] = [:]
  ) -> FileDownloadMetadata {
    var headers = additionalHeaders
    headers["Content-Length"] = String(size)
    headers["ETag"] = tag
    return FileDownloadMetadata(url: url ?? source, status: status, headers: headers)
  }

  private func receive(
    using client: OpenCloudClient, size: Int, transport: SyncStreamingFixture
  ) async throws -> FolderSyncStage {
    var get = try client.request(source, method: "GET", credential: credential)
    get.setValue(etag, forHTTPHeaderField: "If-Match")
    get.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return try await client.receiveSyncStage(
      get, expectedETag: etag, expectedLength: Int64(size),
      requireCurrent: { try await transport.requireCurrent() })
  }

  private func send(
    using client: OpenCloudClient, stage: FolderSyncStage, condition: UploadCondition,
    expected: Set<Int>, transport: SyncStreamingFixture, deadline: ContinuousClock.Instant? = nil
  ) async throws -> HTTPResponse {
    let space = CloudSpace(
      id: "personal", name: "Personal", davRoot: root, rootItemID: "root", isPersonal: true)
    let put = try client.uploadRequest(
      to: source, in: space, length: stage.size, contentType: "application/octet-stream",
      condition: condition, credential: credential)
    return try await client.sendSyncStage(
      put, stage: stage, expected: expected, deadline: deadline,
      requireCurrent: { try await transport.requireCurrent() })
  }
}

private actor SyncStreamingFixture: HTTPTransport, FileDownloadTransport, FileUploadTransport {
  struct Upload: Sendable {
    let request: URLRequest
    let stageURL: URL
    let bytes: Int64
    let sha256: String
    let responseLimit: Int
  }

  private let download: FileDownloadMetadata?
  private let downloadBytes: Int
  private let acknowledgement: FileUploadResponse?
  private let revokeAfterChunk: Int?
  private let revokeAfterUpload: Bool
  private let revokeAfterFirstCheck: Bool
  private var revoked = false
  private(set) var downloads: [URLRequest] = []
  private(set) var deliveredChunks = 0
  private(set) var uploads: [Upload] = []

  init(
    download: FileDownloadMetadata? = nil, downloadBytes: Int = 0,
    acknowledgement: FileUploadResponse? = nil, revokeAfterChunk: Int? = nil,
    revokeAfterUpload: Bool = false, revokeAfterFirstCheck: Bool = false
  ) {
    self.download = download
    self.downloadBytes = downloadBytes
    self.acknowledgement = acknowledgement
    self.revokeAfterChunk = revokeAfterChunk
    self.revokeAfterUpload = revokeAfterUpload
    self.revokeAfterFirstCheck = revokeAfterFirstCheck
  }

  func revoke() { revoked = true }

  func requireCurrent() throws {
    if revoked { throw CancellationError() }
    if revokeAfterFirstCheck { revoke() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    XCTFail("A staged transfer attempted the byte transport")
    throw CloudError.invalidResponse
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    downloads.append(request)
    let metadata = try XCTUnwrap(download)
    try await validate(metadata)
    var remaining = downloadBytes
    while remaining > 0 {
      let length = min(remaining, 64 * 1_024)
      let bytes = Data(repeating: 0xa5, count: length)
      try await consume(bytes)
      deliveredChunks += 1
      if deliveredChunks == revokeAfterChunk { revoke() }
      remaining -= length
    }
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    async throws -> FileUploadResponse
  {
    let file = try FileHandle(forReadingFrom: source)
    defer { try? file.close() }
    var sha256 = SHA256()
    var total: Int64 = 0
    while let chunk = try file.read(upToCount: 64 * 1_024), !chunk.isEmpty {
      sha256.update(data: chunk)
      total += Int64(chunk.count)
    }
    uploads.append(
      Upload(
        request: request, stageURL: source, bytes: total,
        sha256: sha256.finalize().map { String(format: "%02x", $0) }.joined(),
        responseLimit: maximumResponseBytes))
    if revokeAfterUpload { revoke() }
    return try XCTUnwrap(acknowledgement)
  }
}
