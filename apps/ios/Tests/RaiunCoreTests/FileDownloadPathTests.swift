import Foundation
import XCTest

@testable import RaiunCore

private actor DownloadPathTransport: FileDownloadTransport {
  private let finalURL: URL
  private var deliveredBytes = 0

  init(finalURL: URL) { self.finalURL = finalURL }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    try await validate(
      FileDownloadMetadata(
        url: finalURL, status: 200, headers: ["ETag": "\"v1\"", "Content-Length": "6"]))
    let body = Data("abcdef".utf8)
    deliveredBytes += body.count
    try await consume(body)
  }

  func delivered() -> Int { deliveredBytes }
}

final class FileDownloadPathTests: XCTestCase {
  func testCanonicallyEquivalentUnicodeFolderOrFilenameCannotReplaceResponsePath() async throws {
    let pairs = [
      ("dav/spaces/Caf%C3%A9/file.txt", "dav/spaces/Cafe%CC%81/file.txt"),
      ("dav/spaces/storage/Caf%C3%A9.txt", "dav/spaces/storage/Cafe%CC%81.txt"),
    ]
    for (left, right) in pairs {
      for (requested, returned) in [(left, right), (right, left)] {
        let source = url(requested)
        let final = url(returned)
        XCTAssertEqual(source.path, final.path)
        XCTAssertNotEqual(Data(source.path.utf8), Data(final.path.utf8))
        let root = try directory()
        let transport = DownloadPathTransport(finalURL: final)
        do {
          _ = try await FileDownloader(transport: transport).download(
            request: request(source), expectedETag: "\"v1\"", expectedLength: 6,
            destination: root.appendingPathComponent("download.txt"))
          XCTFail("An opaque path must preserve its Unicode bytes, even with the expected ETag.")
        } catch { XCTAssertEqual(error as? FileDownloadError, .invalidResponse) }
        let delivered = await transport.delivered()
        XCTAssertEqual(delivered, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
      }
    }
  }

  func testExactUnicodePathStillPublishesVerifiedFile() async throws {
    for path in ["dav/spaces/Caf%C3%A9/Plan.txt", "dav/spaces/Cafe%CC%81/Plan.txt"] {
      let source = url(path)
      let root = try directory()
      let transport = DownloadPathTransport(finalURL: source)
      let downloaded = try await FileDownloader(transport: transport).download(
        request: request(source), expectedETag: "\"v1\"", expectedLength: 6,
        destination: root.appendingPathComponent("download.txt"))
      XCTAssertEqual(try Data(contentsOf: downloaded), Data("abcdef".utf8))
      let delivered = await transport.delivered()
      XCTAssertEqual(delivered, 6)
    }
  }

  func testEquivalentPercentEscapesRetainExactDecodedPathSemantics() async throws {
    let source = url("dav/spaces/storage/Plan%2Etxt")
    let final = url("dav/spaces/storage/Plan.txt")
    XCTAssertNotEqual(source.absoluteString, final.absoluteString)
    XCTAssertEqual(Data(source.path.utf8), Data(final.path.utf8))
    let root = try directory()
    let downloaded = try await FileDownloader(transport: DownloadPathTransport(finalURL: final))
      .download(
        request: request(source), expectedETag: "\"v1\"", expectedLength: 6,
        destination: root.appendingPathComponent("download.txt"))
    XCTAssertEqual(try Data(contentsOf: downloaded), Data("abcdef".utf8))
  }

  private func url(_ path: String) -> URL {
    URL(string: "https://cloud.example.test/base/" + path)!
  }

  private func request(_ source: URL) -> URLRequest {
    var request = URLRequest(url: source)
    request.httpMethod = "GET"
    request.setValue("Bearer synthetic-token", forHTTPHeaderField: "Authorization")
    request.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
  }

  private func directory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "download-path-\(UUID().uuidString)", isDirectory: true
    ).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
}
