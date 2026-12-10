import Foundation
import XCTest

@testable import RaiunCore

private struct DownloadFixture: FileDownloadTransport {
  enum Finish: Sendable {
    case success, cancelled, networkFailure
    case racingDestination(URL)
  }
  let metadata: FileDownloadMetadata?
  let chunks: [Data]
  var finish: Finish = .success

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    if let metadata { try await validate(metadata) }
    for chunk in chunks { try await consume(chunk) }
    switch finish {
    case .success: return
    case .cancelled: throw CancellationError()
    case .networkFailure: throw URLError(.networkConnectionLost)
    case .racingDestination(let destination): try Data("existing".utf8).write(to: destination)
    }
  }
}

private actor DownloadProgress {
  var values: [Int64] = []
  func record(_ value: Int64) { values.append(value) }
  func snapshot() -> [Int64] { values }
}

final class FileDownloadTests: XCTestCase {
  private let source = URL(string: "https://cloud.example.test/dav/spaces/space/file.txt")!

  func testPublishesVerifiedFileAndReportsMonotonicProgress() async throws {
    let directory = try temporaryDirectory()
    let destination = directory.appendingPathComponent("file.txt")
    let fixture = DownloadFixture(
      metadata: metadata(), chunks: [Data("abc".utf8), Data("def".utf8)])
    let progress = DownloadProgress()
    let result = try await FileDownloader(transport: fixture).download(
      request: request(), expectedETag: "\"v1\"", expectedLength: 6, destination: destination,
      progress: { received, total in
        XCTAssertEqual(total, 6)
        await progress.record(received)
      })
    XCTAssertEqual(result, destination.resolvingSymlinksInPath())
    XCTAssertEqual(try Data(contentsOf: result), Data("abcdef".utf8))
    let values = await progress.snapshot()
    XCTAssertEqual(values, [3, 6])
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: directory.path), ["file.txt"])
    let attributes = try FileManager.default.attributesOfItem(atPath: result.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
  }

  func testRejectsWrongResponseBeforePublishingAndRemovesStaging() async throws {
    let invalid: [(FileDownloadMetadata, Error)] = [
      (metadata(status: 206), CloudError.http(206)),
      (
        metadata(url: URL(string: "https://other.example.test/dav/spaces/space/file.txt")!),
        CloudError.invalidEndpoint
      ),
      (
        metadata(url: source.deletingLastPathComponent().appendingPathComponent("other.txt")),
        FileDownloadError.invalidResponse
      ),
      (
        metadata(headers: ["ETag": "\"other\"", "Content-Length": "6"]),
        FileDownloadError.versionMismatch
      ),
      (
        metadata(headers: ["ETag": "\"v1\"", "Content-Encoding": "gzip"]),
        FileDownloadError.unexpectedEncoding
      ),
      (
        metadata(headers: ["ETag": "\"v1\"", "Content-Length": "5"]), FileDownloadError.sizeMismatch
      ),
      (
        metadata(headers: ["ETag": "\"v1\"", "Content-Length": "-1"]),
        FileDownloadError.sizeMismatch
      ),
      (
        metadata(headers: ["ETag": "\"v1\"", "Content-Range": "bytes 0-5/6"]),
        FileDownloadError.invalidResponse
      ),
      (
        metadata(headers: ["ETag": "\"v1\"", "etag": "\"other\""]),
        FileDownloadError.invalidResponse
      ),
    ]
    for (response, expected) in invalid {
      let directory = try temporaryDirectory()
      let fixture = DownloadFixture(metadata: response, chunks: [Data("abcdef".utf8)])
      do {
        _ = try await FileDownloader(transport: fixture).download(
          request: request(), expectedETag: "\"v1\"",
          expectedLength: 6,
          destination: directory.appendingPathComponent("file"))
        XCTFail("Invalid response published")
      } catch {
        if let expected = expected as? CloudError {
          XCTAssertEqual(error as? CloudError, expected)
        } else {
          XCTAssertEqual(error as? FileDownloadError, expected as? FileDownloadError)
        }
      }
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
  }

  func testRejectedResponseNeverAcquiresAcceptedResponseContinuation() async throws {
    let directory = try temporaryDirectory()
    let fixture = DownloadFixture(metadata: metadata(status: 206), chunks: [Data("abcdef".utf8)])
    let calls = DownloadProgress()
    do {
      _ = try await FileDownloader(transport: fixture).download(
        request: request(), expectedETag: "\"v1\"", expectedLength: 6,
        destination: directory.appendingPathComponent("file"),
        responseAccepted: { await calls.record(1) })
      XCTFail("Partial response must not acquire continuation or publish.")
    } catch { XCTAssertEqual(error as? CloudError, .http(206)) }
    let values = await calls.snapshot()
    XCTAssertTrue(values.isEmpty)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  func testAcceptedResponseCancellationCleansProtectedStagingBeforeAnyBody() async throws {
    let directory = try temporaryDirectory()
    let fixture = DownloadFixture(metadata: metadata(), chunks: [Data("abcdef".utf8)])
    let calls = DownloadProgress()
    do {
      _ = try await FileDownloader(transport: fixture).download(
        request: request(), expectedETag: "\"v1\"", expectedLength: 6,
        destination: directory.appendingPathComponent("file"),
        responseAccepted: {
          await calls.record(1)
          throw CancellationError()
        })
      XCTFail("Revoked admission must not publish.")
    } catch { XCTAssertTrue(error is CancellationError) }
    let values = await calls.snapshot()
    XCTAssertEqual(values, [1])
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  func testRejectsOverrunAndTruncationWithoutLeavingFiles() async throws {
    for content in ["abc", "abcdefg"] {
      let directory = try temporaryDirectory()
      let fixture = DownloadFixture(metadata: metadata(), chunks: [Data(content.utf8)])
      do {
        _ = try await FileDownloader(transport: fixture).download(
          request: request(), expectedETag: "\"v1\"",
          expectedLength: 6,
          destination: directory.appendingPathComponent("file"))
        XCTFail("Incorrect length published")
      } catch { XCTAssertEqual(error as? FileDownloadError, .sizeMismatch) }
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
  }

  func testCancellationAndNetworkFailureRemovePartial() async throws {
    for finish in [DownloadFixture.Finish.cancelled, .networkFailure] {
      let directory = try temporaryDirectory()
      let fixture = DownloadFixture(
        metadata: metadata(), chunks: [Data("abc".utf8)], finish: finish)
      do {
        _ = try await FileDownloader(transport: fixture).download(
          request: request(), expectedETag: "\"v1\"",
          expectedLength: 6,
          destination: directory.appendingPathComponent("file"))
        XCTFail("Failed download published")
      } catch {
        if case .cancelled = finish {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? CloudError, .network)
        }
      }
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
  }

  func testCancellationDuringProgressRemovesPartial() async throws {
    let directory = try temporaryDirectory()
    let fixture = DownloadFixture(
      metadata: metadata(), chunks: [Data("abc".utf8), Data("def".utf8)])
    let download = request()
    let task = Task {
      try await FileDownloader(transport: fixture).download(
        request: download, expectedETag: "\"v1\"",
        expectedLength: 6,
        destination: directory.appendingPathComponent("file"),
        progress: { _, _ in
          withUnsafeCurrentTask { $0?.cancel() }
        })
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled download published")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  func testExistingAndRacingDestinationsAreNeverReplaced() async throws {
    for createBeforeStart in [true, false] {
      let directory = try temporaryDirectory()
      let destination = directory.appendingPathComponent("file")
      if createBeforeStart { try Data("existing".utf8).write(to: destination) }
      let fixture = DownloadFixture(
        metadata: metadata(), chunks: [Data("abcdef".utf8)],
        finish: createBeforeStart ? .success : .racingDestination(destination))
      do {
        _ = try await FileDownloader(transport: fixture).download(
          request: request(), expectedETag: "\"v1\"",
          expectedLength: 6, destination: destination)
        XCTFail("Existing destination replaced")
      } catch { XCTAssertEqual(error as? FileDownloadError, .destinationExists) }
      XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["file"])
    }
  }

  func testEmptyFileStillRequiresValidatedMetadata() async throws {
    for includeMetadata in [true, false] {
      let directory = try temporaryDirectory()
      let destination = directory.appendingPathComponent("empty")
      let fixture = DownloadFixture(
        metadata: includeMetadata
          ? metadata(headers: ["ETag": "\"v1\"", "Content-Length": "0"]) : nil,
        chunks: [])
      do {
        let result = try await FileDownloader(transport: fixture).download(
          request: request(), expectedETag: "\"v1\"",
          expectedLength: 0, destination: destination)
        XCTAssertTrue(includeMetadata)
        XCTAssertEqual(try Data(contentsOf: result).count, 0)
      } catch {
        XCTAssertFalse(includeMetadata)
        XCTAssertEqual(error as? FileDownloadError, .invalidResponse)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
      }
    }
  }

  func testRequestRequiresConditionalIdentityGETAndSecureSource() async throws {
    var invalid: [URLRequest] = []
    var noCondition = request()
    noCondition.setValue(nil, forHTTPHeaderField: "If-Match")
    invalid.append(noCondition)
    var encoded = request()
    encoded.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
    invalid.append(encoded)
    var insecure = request()
    insecure.url = URL(string: "http://cloud.example.test/file")!
    invalid.append(insecure)
    var cookie = request()
    cookie.setValue("session=synthetic", forHTTPHeaderField: "Cookie")
    invalid.append(cookie)
    for value in invalid {
      let directory = try temporaryDirectory()
      let fixture = DownloadFixture(metadata: metadata(), chunks: [Data("abcdef".utf8)])
      do {
        _ = try await FileDownloader(transport: fixture).download(
          request: value, expectedETag: "\"v1\"", expectedLength: 6,
          destination: directory.appendingPathComponent("file"))
        XCTFail("Unsafe request accepted")
      } catch { XCTAssertTrue(error is CloudError || error is FileDownloadError) }
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
  }

  private func request() -> URLRequest {
    var request = URLRequest(url: source)
    request.httpMethod = "GET"
    request.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
  }

  private func metadata(
    url: URL? = nil, status: Int = 200,
    headers: [String: String] = ["ETag": "\"v1\"", "Content-Length": "6"]
  ) -> FileDownloadMetadata {
    FileDownloadMetadata(url: url ?? source, status: status, headers: headers)
  }

  private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "raiun-download-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    return directory
  }
}
