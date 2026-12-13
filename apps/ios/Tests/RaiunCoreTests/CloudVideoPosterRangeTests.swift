import Foundation
import XCTest

@testable import RaiunCore

final class CloudVideoPosterRangeTests: XCTestCase {
  private let url = URL(string: "https://cloud.example.test/dav/spaces/space/clip.mp4")!

  func testReadsOnlyTheRequestedExactRangeOnAnUnmeteredConnection() async throws {
    let fixture = CloudVideoRangeFixture(response: response(), bytes: Data([12, 13, 14, 15]))
    let source = try makeSource(fixture)
    let result = try await source.read(offset: 12, count: 4)
    XCTAssertEqual(result, Data([12, 13, 14, 15]))
    let requests = await fixture.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(request.url, url)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=12-15")
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertFalse(request.allowsCellularAccess)
    #if canImport(Darwin)
      XCTAssertFalse(request.allowsExpensiveNetworkAccess)
      XCTAssertFalse(request.allowsConstrainedNetworkAccess)
    #endif
  }

  func testRejectsUnconditionalRedirectedMismatchedOrEncodedResponseBeforeBody() async throws {
    let baseline = response().headers
    func replacing(_ header: String, with value: String) -> [String: String] {
      baseline.merging([header: value]) { _, replacement in replacement }
    }
    let invalid: [(FileDownloadMetadata, FileDownloadError)] = [
      (response(status: 200), .invalidResponse),
      (response(status: 302), .invalidResponse),
      (response(url: url.appendingPathExtension("other")), .invalidResponse),
      (response(headers: replacing("Content-Range", with: "bytes 12-15/65")), .invalidResponse),
      (response(headers: replacing("Content-Range", with: "bytes 13-16/64")), .invalidResponse),
      (response(headers: replacing("ETag", with: "\"changed\"")), .versionMismatch),
      (response(headers: replacing("OC-FileId", with: "other")), .versionMismatch),
      (response(headers: replacing("Content-Encoding", with: "gzip")), .unexpectedEncoding),
      (response(headers: replacing("Content-Length", with: "3")), .sizeMismatch),
    ]
    for (metadata, failure) in invalid {
      let fixture = CloudVideoRangeFixture(response: metadata, bytes: Data([1, 2, 3, 4]))
      let source = try makeSource(fixture)
      do {
        _ = try await source.read(offset: 12, count: 4)
        XCTFail("A nonmatching HTTP response provided video bytes")
      } catch { XCTAssertEqual(error as? FileDownloadError, failure) }
      let bodyStarted = await fixture.bodyStarted
      XCTAssertFalse(bodyStarted)
    }
  }

  func testRejectsTruncatedOverlongAndRevokedBytes() async throws {
    for length in [3, 5] {
      let fixture = CloudVideoRangeFixture(response: response(), bytes: Data(count: length))
      let source = try makeSource(fixture)
      do {
        _ = try await source.read(offset: 12, count: 4)
        XCTFail("A mismatched body length was accepted")
      } catch { XCTAssertEqual(error as? FileDownloadError, .sizeMismatch) }
    }
    let fixture = CloudVideoRangeFixture(response: response(), bytes: Data(count: 4))
    let source = try makeSource(fixture) {
      if await fixture.bodyStarted { throw CancellationError() }
    }
    do {
      _ = try await source.read(offset: 12, count: 4)
      XCTFail("A range crossed a revoked owner boundary")
    } catch is CancellationError {}
  }

  func testAttemptsAreBoundedAcrossCopiesOfTheSameSource() async throws {
    let fixture = CloudVideoRangeFixture(response: response(), bytes: Data(count: 4))
    let source = try makeSource(fixture)
    let sameSource = source
    for _ in 0..<CloudVideoPosterRangeSource.maximumReads {
      _ = try await source.read(offset: 12, count: 4)
    }
    do {
      _ = try await sameSource.read(offset: 12, count: 4)
      XCTFail("An exhausted range source started another request")
    } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    let requests = await fixture.requests
    XCTAssertEqual(requests.count, CloudVideoPosterRangeSource.maximumReads)
  }

  func testAggregateByteBudgetAndInvalidOffsetsStopBeforeNetwork() async throws {
    let count = CloudVideoPosterRangeSource.maximumChunkBytes
    let length = CloudVideoPosterRangeSource.maximumReadBytes * 2
    let metadata = response(headers: [
      "ETag": "\"v1\"", "OC-FileId": "file", "Content-Length": String(count),
      "Content-Range": "bytes 0-\(count - 1)/\(length)",
    ])
    let fixture = CloudVideoRangeFixture(response: metadata, bytes: Data(count: count))
    let source = try makeSource(fixture, length: length)
    for (offset, requested) in [(-1, 4), (length, 1), (0, count + 1), (length - 2, 4)] {
      do {
        _ = try await source.read(offset: offset, count: requested)
        XCTFail("An invalid range reached the transport")
      } catch { XCTAssertEqual(error as? FileDownloadError, .invalidRequest) }
    }
    let allowed = Int(CloudVideoPosterRangeSource.maximumReadBytes) / count
    for _ in 0..<allowed { _ = try await source.read(offset: 0, count: count) }
    do {
      _ = try await source.read(offset: 0, count: 1)
      XCTFail("The byte budget did not stop a further read")
    } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    let requests = await fixture.requests
    XCTAssertEqual(requests.count, allowed)
  }

  func testRequiresAValidOrdinaryVideoAndMatchingContainerHeader() throws {
    func candidate(name: String, etag: String?, encrypted: Bool = false, type: String? = nil)
      -> CloudItem
    {
      CloudItem(
        id: "file", name: name, url: url, isFolder: false, size: 64, modifiedAt: nil,
        etag: etag, isEncryptedBoundary: encrypted, listedContentType: type)
    }
    XCTAssertTrue(CloudVideoPosterRangeSource.supports(candidate(name: "clip.MOV", etag: "\"v1\"")))
    XCTAssertTrue(
      CloudVideoPosterRangeSource.supports(
        candidate(name: "clip", etag: "\"v1\"", type: "video/mp4")))
    XCTAssertFalse(
      CloudVideoPosterRangeSource.supports(candidate(name: "clip.mp4", etag: "W/\"v1\"")))
    XCTAssertFalse(
      CloudVideoPosterRangeSource.supports(
        candidate(name: "clip.mp4", etag: "\"v1\"", encrypted: true)))
    XCTAssertFalse(
      CloudVideoPosterRangeSource.supports(
        candidate(name: "clip.mp4", etag: "\"v1\"", type: "image/png")))
    let mp4 = Data([0, 0, 0, 24] + Array("ftypisom".utf8))
    XCTAssertTrue(VideoPosterContainer.mp4.acceptsHeader(mp4, length: 64))
    XCTAssertFalse(VideoPosterContainer.mov.acceptsHeader(mp4, length: 64))
    XCTAssertFalse(VideoPosterContainer.mp4.acceptsHeader(mp4, length: 18))
  }

  private func response(status: Int = 206, url: URL? = nil, headers: [String: String]? = nil)
    -> FileDownloadMetadata
  {
    FileDownloadMetadata(
      url: url ?? self.url, status: status,
      headers: headers ?? [
        "ETag": "\"v1\"", "OC-FileId": "file", "Content-Length": "4",
        "Content-Range": "bytes 12-15/64",
      ])
  }

  private func makeSource(
    _ transport: CloudVideoRangeFixture, length: Int64 = 64,
    requireCurrent: @escaping @Sendable () async throws -> Void = {}
  ) throws -> CloudVideoPosterRangeSource {
    let item = CloudItem(
      id: "file", name: "clip.mp4", url: url, isFolder: false, size: length, modifiedAt: nil,
      etag: "\"v1\"")
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("Bearer synthetic", forHTTPHeaderField: "Authorization")
    request.setValue(item.etag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return try CloudVideoPosterRangeSource(
      item: item, request: request, transport: transport, requireCurrent: requireCurrent)
  }
}

private actor CloudVideoRangeFixture: FileDownloadTransport {
  let response: FileDownloadMetadata
  let bytes: Data
  private(set) var requests: [URLRequest] = []
  private(set) var bodyStarted = false

  init(response: FileDownloadMetadata, bytes: Data) {
    self.response = response
    self.bytes = bytes
  }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    requests.append(request)
    try await validate(response)
    bodyStarted = true
    try await consume(bytes)
  }
}
