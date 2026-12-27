import Foundation
import XCTest

@testable import RaiunCore

final class DrawingThumbnailTests: XCTestCase {
  private let space = CloudSpace(
    id: "test-space", name: "Personal",
    davRoot: SearchFixtures.server.appendingPathComponent("dav/spaces/test-root"),
    rootItemID: "test-root", isPersonal: true)
  private let raster = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jX1sAAAAASUVORK5CYII="
  )!

  func testDrawingFormatsDoNotEnableAutomaticThumbnails() {
    for name in ["Plan.drawio", "Sketch.excalidraw", "Flow.VSDX"] {
      let file = item(name)
      XCTAssertTrue(FileThumbnailClient.supportsDrawingPreview(file, in: space))
      XCTAssertFalse(FileThumbnailClient.supports(file))
    }
    for file in [
      item("script.svg"), item("plan.drawio", etag: "W/\"1\""), item("plan.drawio", folder: true),
      item("plan.drawio", encrypted: true),
    ] {
      XCTAssertFalse(FileThumbnailClient.supportsDrawingPreview(file, in: space))
    }
  }

  func testPreviewRequestsOnlyTheThumbnailAndBracketsTheExactDrawing() async throws {
    let file = item()
    let url = try previewURL(file)
    let transport = SearchFixtureTransport([
      rootMetadata, metadata(file), HTTPResponse(status: 200, body: raster, url: url),
      metadata(file),
    ])
    let result = try await read(file, transport)
    XCTAssertEqual(result, raster)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND", "GET", "PROPFIND"])
    XCTAssertEqual(requests.map(\.url), [space.davRoot, file.url, url, file.url])
    let preview = try XCTUnwrap(requests.first(where: { $0.httpMethod == "GET" }))
    XCTAssertEqual(preview.value(forHTTPHeaderField: "If-Match"), file.etag)
    XCTAssertEqual(preview.value(forHTTPHeaderField: "Accept"), "image/png, image/jpeg")
    XCTAssertFalse(preview.httpShouldHandleCookies)
    XCTAssertNil(preview.httpBody)
    XCTAssertEqual(url.query, "preview=1&x=512&y=512&a=1&scalingup=0&c=original")
    let limits = await transport.recordedBounds()
    XCTAssertEqual(limits[2], FileThumbnailClient.maximumBytes)
  }

  func testFileReplacementOrVersionChangeOnEitherSideWithholdsPreview() async throws {
    let file = item()
    let response = HTTPResponse(status: 200, body: raster, url: try previewURL(file))
    let edited = metadata(item(etag: "\"new\""))
    let replaced = metadata(item(id: "different"))
    for (steps, count) in [
      ([rootMetadata, edited], 2), ([rootMetadata, replaced], 2),
      ([rootMetadata, metadata(file), response, edited], 4),
      ([rootMetadata, metadata(file), response, replaced], 4),
    ] {
      let transport = SearchFixtureTransport(steps)
      do {
        _ = try await read(file, transport)
        XCTFail("A drawing preview escaped its captured source.")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, count)
    }
  }

  func testUnavailableAndRawResponsesNeverRequestTheOriginal() async throws {
    let file = item()
    let url = try previewURL(file)
    for response in [
      HTTPResponse(status: 404, body: Data(), url: url),
      HTTPResponse(status: 425, body: Data(), url: url),
      HTTPResponse(status: 200, body: Data("<mxfile/>".utf8), url: url),
      HTTPResponse(status: 200, body: raster, contentRange: "bytes 0-67/68", url: url),
    ] {
      let transport = SearchFixtureTransport([rootMetadata, metadata(file), response])
      let bytes = try await read(file, transport)
      XCTAssertNil(bytes)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [space.davRoot, file.url, url])
      XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND", "GET"])
    }
  }

  func testThumbnailRedirectOrScopeLossDoesNotPublishTheRaster() async throws {
    let file = item()
    let redirected = SearchFixtureTransport([
      rootMetadata, metadata(file), HTTPResponse(status: 200, body: raster, url: file.url),
    ])
    do {
      _ = try await read(file, redirected)
      XCTFail("A thumbnail was accepted from an unexpected address.")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }

    let response = HTTPResponse(status: 200, body: raster, url: try previewURL(file))
    let cancelled = SearchFixtureTransport(
      [rootMetadata, metadata(file), response], cancelAtRequest: 3)
    let client = FileThumbnailClient(account: SearchFixtures.account, transport: cancelled)
    let space = self.space
    do {
      _ = try await Task {
        try await client.drawingPreview(
          for: file, in: space, credential: SearchFixtures.credential, metadataTransport: cancelled,
          requireCurrent: {})
      }.value
      XCTFail("A retired scope published the raster.")
    } catch is CancellationError {}
    let requests = await cancelled.recorded()
    XCTAssertEqual(requests.count, 3)
  }

  private func read(_ file: CloudItem, _ transport: SearchFixtureTransport) async throws -> Data? {
    try await FileThumbnailClient(account: SearchFixtures.account, transport: transport)
      .drawingPreview(
        for: file, in: space, credential: SearchFixtures.credential, metadataTransport: transport,
        requireCurrent: {})
  }

  private func previewURL(_ file: CloudItem) throws -> URL {
    try FileThumbnailClient.drawingPreviewURL(for: file, in: space, server: SearchFixtures.server)
  }

  private func item(
    _ name: String = "Plan.drawio", id: String = "drawing-id", etag: String = "\"original\"",
    folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: name, url: space.davRoot.appendingPathComponent(name), isFolder: folder,
      size: 12,
      modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }

  private var rootMetadata: HTTPResponse {
    HTTPResponse(
      status: 207,
      body: SearchFixtures.document([
        SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true)
      ]), url: space.davRoot)
  }

  private func metadata(_ file: CloudItem) -> HTTPResponse {
    let properties =
      "<d:getcontentlength>12</d:getcontentlength><d:getetag>\(file.etag!)</d:getetag>"
    return HTTPResponse(
      status: 207,
      body: SearchFixtures.document([
        SearchFixtures.row(file.url.absoluteString, id: file.id, extra: properties)
      ]), url: file.url)
  }
}
