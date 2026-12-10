import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import RaiunCore

final class FileThumbnailTests: XCTestCase {
  func testScopedReadUsesOnlyTheBoundedDAVPreviewQuery() async throws {
    let body = try png(width: 128, height: 72)
    let transport = SearchFixtureTransport([HTTPResponse(status: 200, body: body)])
    let asset = item()
    let preview = try await makeClient(transport).preview(
      for: asset, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
    XCTAssertEqual(preview, body)
    let requests = await transport.recorded()
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(requests.count, 1)
    let read = try XCTUnwrap(requests.first)
    let url = try XCTUnwrap(read.url)
    let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(url.path, asset.url.path)
    XCTAssertEqual(
      components.percentEncodedQuery, "preview=1&x=128&y=128&a=1&scalingup=0&c=e%26%2B")
    XCTAssertEqual(read.httpMethod, "GET")
    XCTAssertEqual(
      read.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-versions-token")
    XCTAssertNil(read.httpBody)
    XCTAssertEqual(bounds, [2_097_152])
  }

  func testForeignEncryptedAndOrdinaryNonMediaItemsDoNotSendRequests() async throws {
    let transport = SearchFixtureTransport([])
    let client = makeClient(transport)
    for candidate in [item(name: "notice.txt"), item(encrypted: true), item(folder: true)] {
      let result = try await client.preview(
        for: candidate, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTAssertNil(result)
    }
    let foreign = item(url: URL(string: "https://foreign.example.test/install/video.mp4")!)
    do {
      _ = try await client.preview(
        for: foreign, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTFail("A foreign thumbnail reached the credential-bearing transport")
    } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testUnsupportedPreviewAndRangeOrExcessResponsesDoNotFallBackToOriginal() async throws {
    let ranges = HTTPResponse(status: 200, body: Data([0]), contentRange: "bytes 0-0/1")
    let cases: [(HTTPResponse, CloudError?)] = [
      (HTTPResponse(status: 404, body: Data()), nil),
      (HTTPResponse(status: 302, body: Data()), .http(302)),
      (ranges, .invalidResponse),
      (
        HTTPResponse(status: 200, body: Data(repeating: 0, count: 2_097_153)),
        .responseTooLarge
      ),
    ]
    for (response, error) in cases {
      let transport = SearchFixtureTransport([response])
      do {
        let result = try await makeClient(transport).preview(
          for: item(), in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTAssertNil(error)
        XCTAssertNil(result)
      } catch let actual as CloudError { XCTAssertEqual(actual, error) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testDecoderAcceptsSmallSingleFrameAndRejectsOversizedOrNonImageData() throws {
    let small = try XCTUnwrap(FileThumbnailImage.decode(png(width: 120, height: 64)))
    XCTAssertEqual(small.width, 120)
    XCTAssertEqual(small.height, 64)
    XCTAssertNil(try FileThumbnailImage.decode(png(width: 513, height: 64)))
    XCTAssertNil(FileThumbnailImage.decode(Data("unrelated server content".utf8)))
    XCTAssertNil(FileThumbnailImage.decode(Data()))
  }

  func testSharedStillImageCanDownsampleWithoutChangingThumbnailAdmission() throws {
    let original = try png(width: 1_400, height: 1_000)
    XCTAssertNil(FileThumbnailImage.decode(original))
    let shared = try XCTUnwrap(FileThumbnailImage.decodeSharedStillImage(original))
    XCTAssertEqual(shared.width, FileThumbnailClient.maximumDimension)
    XCTAssertGreaterThan(shared.height, 0)
    XCTAssertLessThan(shared.height, shared.width)
    XCTAssertNil(FileThumbnailImage.decodeSharedStillImage(Data("unrelated server content".utf8)))
  }

  private func makeClient(_ transport: SearchFixtureTransport) -> FileThumbnailClient {
    FileThumbnailClient(account: FileVersionsFixtures.account, transport: transport)
  }

  private func item(
    name: String = "video.mp4", url: URL? = nil, encrypted: Bool = false, folder: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: "storage!synthetic", name: name,
      url: url ?? FileVersionsFixtures.space.davRoot.appendingPathComponent(name),
      isFolder: folder, size: folder ? nil : 12, modifiedAt: nil, etag: "\"e&+\"",
      isEncryptedBoundary: encrypted)
  }

  private func png(width: Int, height: Int) throws -> Data {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try XCTUnwrap(context.makeImage())
    let bytes = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(
        bytes as CFMutableData, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return bytes as Data
  }
}
