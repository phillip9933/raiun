import Foundation
import XCTest

@testable import RaiunCore

private actor OrdinaryCopyTransportFixture: FileDownloadTransport {
  enum Step: Sendable {
    case headers(FileDownloadMetadata)
    case ignoreRejectedHeaders(FileDownloadMetadata)
    case body(Data)
    case retire
  }

  let steps: [Step]
  private(set) var requests: [URLRequest] = []
  private(set) var retired = false

  init(_ steps: [Step]) { self.steps = steps }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    requests.append(request)
    for step in steps {
      switch step {
      case .headers(let headers): try await validate(headers)
      case .ignoreRejectedHeaders(let headers): _ = try? await validate(headers)
      case .body(let bytes): try await consume(bytes)
      case .retire: retired = true
      }
    }
  }
}

final class OrdinaryFileCopyReaderTests: XCTestCase {
  func testFreshVersionAndExactBinaryBytesWithoutALocalFile() async throws {
    let item = item(size: 5)
    let first = Data([0xef, 0xbb, 0xbf])
    let last = Data([0xff, 0x00])
    let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = OrdinaryCopyTransportFixture([.headers(headers(item)), .body(first), .body(last)])
    let result = try await reader(proof, body).read(
      for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
      requireCurrent: {})
    XCTAssertEqual(result.name, item.name)
    XCTAssertEqual(result.bytes, first + last)
    let lookups = await proof.recorded()
    let downloads = await body.requests
    XCTAssertEqual(lookups.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertEqual(downloads.count, 1)
    XCTAssertEqual(downloads.first?.value(forHTTPHeaderField: "If-Match"), "\"copy-v1\"")
    XCTAssertEqual(downloads.first?.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
  }

  func testRefusesAnUnsupportedSizeBeforeLookingUpCredentialsOrNetwork() async throws {
    let item = item(size: Int64(OrdinaryFileCopyReader.maximumBytes + 1))
    let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = OrdinaryCopyTransportFixture([])
    do {
      _ = try await reader(proof, body).read(
        for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrent: { XCTFail("No admission callback should run for an oversized file") })
      XCTFail("An oversized file entered the copy reader")
    } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    let lookups = await proof.recorded()
    let requests = await body.requests
    XCTAssertTrue(lookups.isEmpty)
    XCTAssertTrue(requests.isEmpty)
  }

  func testWrongVersionAndInvalidByteCountCannotReachTheShareSurface() async throws {
    let item = item(size: 3)
    let cases: [[OrdinaryCopyTransportFixture.Step]] = [
      [.headers(headers(item, tag: "\"wrong\"")), .body(Data([1, 2, 3]))],
      [.ignoreRejectedHeaders(headers(item, tag: "\"wrong\"")), .headers(headers(item))],
      [.headers(headers(item)), .body(Data([1, 2]))],
      [.headers(headers(item)), .body(Data([1, 2, 3, 4]))],
      [.body(Data([1, 2, 3]))],
    ]
    for steps in cases {
      let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = OrdinaryCopyTransportFixture(steps)
      do {
        _ = try await reader(proof, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
          requireCurrent: {})
        XCTFail("The reader published an invalid response")
      } catch { XCTAssertTrue(error is FileDownloadError) }
    }
  }

  func testAnAccountOrWindowChangeStopsAResponseWithPreviouslyAcceptedBytes() async throws {
    let item = item(size: 3)
    let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = OrdinaryCopyTransportFixture([
      .headers(headers(item)), .body(Data([0])), .retire, .body(Data([1, 2])),
    ])
    do {
      _ = try await reader(proof, body).read(
        for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrent: {
          if await body.retired { throw CancellationError() }
        })
      XCTFail("Data crossed the retired scope")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  private func reader(
    _ proof: SearchFixtureTransport, _ body: OrdinaryCopyTransportFixture
  ) -> OrdinaryFileCopyReader {
    OrdinaryFileCopyReader(
      account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
  }

  private func item(size: Int64) -> CloudItem {
    let name = "Summary.pdf"
    return CloudItem(
      id: "file-1", name: name,
      url: FileVersionsFixtures.space.davRoot.appendingPathComponent(name),
      isFolder: false, size: size, modifiedAt: nil, etag: "\"copy-v1\"")
  }

  private func headers(_ item: CloudItem, tag: String = "\"copy-v1\"") -> FileDownloadMetadata {
    return FileDownloadMetadata(
      url: item.url, status: 200,
      headers: [
        "ETag": tag, "Content-Length": String(item.size ?? 0), "Content-Type": "application/pdf",
      ])
  }
}
