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

  func testExtensionlessServerImageAndVideoUseTheSameBoundedPreview() async throws {
    let body = try png(width: 128, height: 72)
    let transport = SearchFixtureTransport([
      HTTPResponse(status: 200, body: body),
      HTTPResponse(status: 200, body: body),
    ])
    let client = makeClient(transport)
    let assets = [
      item(name: "photo", contentType: "image/jpeg"),
      item(name: "clip", contentType: "video/mp4"),
    ]
    for asset in assets {
      let result = try await client.preview(
        for: asset, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTAssertEqual(result, body)
    }
    let requests = await transport.recorded()
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(requests.compactMap { $0.url?.path }, assets.map { $0.url.path })
    XCTAssertTrue(
      requests.allSatisfy { $0.url?.query?.hasPrefix("preview=1&x=128&y=128&") == true })
    XCTAssertEqual(bounds, [2_097_152, 2_097_152])
    XCTAssertTrue(FileThumbnailClient.supports(item(name: "photo.jpg")))
    XCTAssertTrue(FileThumbnailClient.supports(item(name: "clip.mp4")))
  }

  func testProcessingVideoRetriesTheSameBoundedRequestAndReturnsThePoster() async throws {
    let body = try png(width: 128, height: 72)
    let transport = SearchFixtureTransport([
      HTTPResponse(status: 425, body: Data()),
      HTTPResponse(status: 200, body: body),
    ])
    let preview = try await makeClient(transport).preview(
      for: item(), in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
      requireCurrentBeforeRetry: {})
    XCTAssertEqual(preview, body)
    let image = try XCTUnwrap(preview.flatMap(FileThumbnailImage.decode))
    XCTAssertEqual(image.width, 128)
    XCTAssertEqual(image.height, 72)
    let requests = await transport.recorded()
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests.first, requests.last)
    XCTAssertEqual(bounds, [2_097_152, 2_097_152])
  }

  func testProcessingVideoRetriesAtMostOnceAndRequiresARecheck() async throws {
    let processing = HTTPResponse(status: 425, body: Data())
    let withoutRecheck = SearchFixtureTransport([processing])
    do {
      _ = try await makeClient(withoutRecheck).preview(
        for: item(), in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTFail("Processing should leave the preview unavailable")
    } catch let error as CloudError { XCTAssertEqual(error, .http(425)) }
    let requestsWithoutRecheck = await withoutRecheck.recorded()
    XCTAssertEqual(requestsWithoutRecheck.count, 1)

    let stillProcessing = SearchFixtureTransport([processing, processing])
    do {
      _ = try await makeClient(stillProcessing).preview(
        for: item(), in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrentBeforeRetry: {})
      XCTFail("Processing should leave the preview unavailable after one retry")
    } catch let error as CloudError { XCTAssertEqual(error, .http(425)) }
    let requestsWhileProcessing = await stillProcessing.recorded()
    XCTAssertEqual(requestsWhileProcessing.count, 2)
  }

  func testProcessingVideoDoesNotRetryAfterCancellation() async throws {
    let transport = SearchFixtureTransport([HTTPResponse(status: 425, body: Data())])
    let client = makeClient(transport)
    let asset = item()
    let task = Task {
      try await client.preview(
        for: asset, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrentBeforeRetry: {
          withUnsafeCurrentTask { $0?.cancel() }
        })
    }
    do {
      _ = try await task.value
      XCTFail("The canceled task should stop before the retry")
    } catch is CancellationError {}
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testProcessingVideoDoesNotRetryWhenTheScopeRecheckFails() async throws {
    let transport = SearchFixtureTransport([HTTPResponse(status: 425, body: Data())])
    do {
      _ = try await makeClient(transport).preview(
        for: item(), in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrentBeforeRetry: { throw CancellationError() })
      XCTFail("The invalidated scope should stop the retry")
    } catch is CancellationError {}
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testForeignEncryptedAndOrdinaryNonMediaItemsDoNotSendRequests() async throws {
    let transport = SearchFixtureTransport([])
    let client = makeClient(transport)
    let rejected = [
      item(name: "notice.txt"),
      item(name: "sound", contentType: "audio/mpeg"),
      item(name: "document", contentType: "application/pdf"),
      item(name: "encrypted", encrypted: true, contentType: "image/jpeg"),
      item(name: "folder", folder: true, contentType: "video/mp4"),
    ]
    for candidate in rejected {
      let result = try await client.preview(
        for: candidate, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTAssertNil(result)
    }
    let foreign = item(
      name: "video", url: URL(string: "https://foreign.example.test/install/video")!,
      contentType: "video/mp4")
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
      (HTTPResponse(status: 429, body: Data()), .http(429)),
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
          for: item(), in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
          requireCurrentBeforeRetry: { XCTFail("Only 425 should recheck for a retry") })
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

  func testDrawingDecoderOnlyAcceptsCompleteSmallRasters() throws {
    let image = try png(width: 120, height: 64)
    XCTAssertEqual(FileThumbnailImage.decodeDrawingPreview(image)?.width, 120)
    XCTAssertNil(FileThumbnailImage.decodeDrawingPreview(Data(image.dropLast())))
    XCTAssertNil(FileThumbnailImage.decodeDrawingPreview(Data("<mxfile/>".utf8)))
    XCTAssertNil(try FileThumbnailImage.decodeDrawingPreview(png(width: 513, height: 64)))
  }

  func testServerGIFPreviewUsesFirstFrameAndRejectsAnOversizedCanvas() throws {
    // Two 8 by 6 frames, red then blue, generated with Pillow.
    let encoded =
      "R0lGODlhCAAGAIEAAPAAAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQAMgAAACwAAAAACAAG"
      + "AAAIDgABCBxIsKDBgwgTDgwIACH5BAEyAAEALAAAAAAIAAYAgQAA8AAAAAAAAAAAAAgOAAEIHEiwoMGDCBMODAgAOw=="
    let gif = try XCTUnwrap(Data(base64Encoded: encoded))
    XCTAssertNil(FileThumbnailImage.decodeDrawingPreview(gif))
    let first = try XCTUnwrap(FileThumbnailImage.decode(gif))
    XCTAssertEqual(first.width, 8)
    XCTAssertEqual(first.height, 6)
    let sample = try XCTUnwrap(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue))
    sample.draw(first, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixel = try XCTUnwrap(sample.data).assumingMemoryBound(to: UInt8.self)
    XCTAssertGreaterThan(pixel[0], pixel[2])

    var oversizedCanvas = gif
    oversizedCanvas[6] = 1
    oversizedCanvas[7] = 2
    XCTAssertNil(FileThumbnailImage.decode(oversizedCanvas))
    XCTAssertNil(FileThumbnailImage.decodeSharedStillImage(gif))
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
    name: String = "video.mp4", url: URL? = nil, encrypted: Bool = false, folder: Bool = false,
    contentType: String? = nil
  ) -> CloudItem {
    CloudItem(
      id: "storage!synthetic", name: name,
      url: url ?? FileVersionsFixtures.space.davRoot.appendingPathComponent(name),
      isFolder: folder, size: folder ? nil : 12, modifiedAt: nil, etag: "\"e&+\"",
      isEncryptedBoundary: encrypted, listedContentType: contentType)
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
