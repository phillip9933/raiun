import Foundation
import XCTest

@testable import RaiunCore

private actor DownloadETagTransport: FileDownloadTransport {
  private let version: String?
  private var started = 0
  private var deliveredBytes = 0

  init(version: String?) { self.version = version }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    started += 1
    var headers = ["Content-Length": "6"]
    if let version { headers["ETag"] = version }
    try await validate(FileDownloadMetadata(url: request.url!, status: 200, headers: headers))
    let body = Data("abcdef".utf8)
    deliveredBytes += body.count
    try await consume(body)
  }

  func effects() -> [Int] { [started, deliveredBytes] }
}

final class FileDownloadETagTests: XCTestCase {
  private let composed = "\"\u{e9}\""
  private let decomposed = "\"e\u{301}\""

  func testByteDifferentCanonicalIfMatchIsRejectedBeforeTransportOrStaging() async throws {
    XCTAssertEqual(composed, decomposed)
    XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
    XCTAssertNoThrow(try OpenCloudClient.strongETag(composed))
    let root = try directory()
    let transport = DownloadETagTransport(version: composed)
    do {
      _ = try await FileDownloader(transport: transport).download(
        request: request(version: decomposed), expectedETag: composed, expectedLength: 6,
        destination: root.appendingPathComponent("file.txt"))
      XCTFail("An opaque request version cannot use linguistic Unicode equality.")
    } catch { XCTAssertEqual(error as? FileDownloadError, .invalidRequest) }
    let effects = await transport.effects()
    XCTAssertEqual(effects, [0, 0])
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testByteDifferentCanonicalResponseETagCannotDeliverOrPublishBytes() async throws {
    let root = try directory()
    let transport = DownloadETagTransport(version: decomposed)
    do {
      _ = try await FileDownloader(transport: transport).download(
        request: request(version: composed), expectedETag: composed, expectedLength: 6,
        destination: root.appendingPathComponent("file.txt"))
      XCTFail("A matching spelling cannot substitute different opaque response-version bytes.")
    } catch { XCTAssertEqual(error as? FileDownloadError, .versionMismatch) }
    let effects = await transport.effects()
    XCTAssertEqual(effects, [1, 0])
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testExactASCIIAndLatin1StrongVersionsStillPublishVerifiedBytes() async throws {
    for version in ["\"v1\"", composed] {
      let root = try directory()
      let transport = DownloadETagTransport(version: version)
      let file = try await FileDownloader(transport: transport).download(
        request: request(version: version), expectedETag: version, expectedLength: 6,
        destination: root.appendingPathComponent("file.txt"))
      XCTAssertEqual(try Data(contentsOf: file), Data("abcdef".utf8))
      let effects = await transport.effects()
      XCTAssertEqual(effects, [1, 6])
    }
  }

  func testMissingWeakAndWhitespaceChangedResponseVersionsRemainRejected() async throws {
    for response in [nil, "W/\"v1\"", " \"v1\"", "\"v1\" "] {
      let root = try directory()
      let transport = DownloadETagTransport(version: response)
      do {
        _ = try await FileDownloader(transport: transport).download(
          request: request(version: "\"v1\""), expectedETag: "\"v1\"", expectedLength: 6,
          destination: root.appendingPathComponent("file.txt"))
        XCTFail("Missing or altered version metadata published bytes.")
      } catch { XCTAssertEqual(error as? FileDownloadError, .versionMismatch) }
      let effects = await transport.effects()
      XCTAssertEqual(effects, [1, 0])
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
  }

  private func request(version: String) -> URLRequest {
    var request = URLRequest(
      url: URL(string: "https://cloud.example.test/dav/spaces/storage/file.txt")!)
    request.httpMethod = "GET"
    request.setValue(version, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
  }

  private func directory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "download-etag-\(UUID().uuidString)", isDirectory: true
    ).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
}
