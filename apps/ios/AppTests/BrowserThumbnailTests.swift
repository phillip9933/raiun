import RaiunCore
import UIKit
import XCTest

@testable import Raiun

@MainActor
final class BrowserThumbnailTests: XCTestCase {
  @MainActor private final class SuspendedReads {
    var started = 0
    var continuations: [CheckedContinuation<Data?, Never>] = []

    func read() async -> Data? {
      started += 1
      return await withCheckedContinuation { continuations.append($0) }
    }

    func finish(_ data: Data) {
      let active = continuations
      continuations.removeAll()
      for continuation in active { continuation.resume(returning: data) }
    }
  }

  func testThumbnailLimitAndInvalidationDropQueuedAndLateResults() async throws {
    let thumbnails = BrowserThumbnails()
    let reads = SuspendedReads()
    let keys = (0..<4).map { key(id: String($0)) }
    let bytes = try png()
    let tasks = keys.map { key in
      Task {
        await thumbnails.load(key, current: { true }, read: { await reads.read() })
      }
    }
    for _ in 0..<250 {
      if reads.started >= 3 { break }
      try? await Task.sleep(for: .milliseconds(2))
    }
    XCTAssertEqual(reads.started, 3)
    thumbnails.invalidate()
    // End every active read before awaiting its task. One queued old read never starts.
    reads.finish(bytes)
    for work in tasks { await work.value }
    XCTAssertEqual(reads.started, 3)
    XCTAssertTrue(thumbnails.images.isEmpty)
  }

  func testCompletedThumbnailStaysBoundToItsExactBrowserEpoch() async throws {
    let thumbnails = BrowserThumbnails()
    let first = key(id: "media")
    let newer = key(id: "media")
    let bytes = try png()
    await thumbnails.load(first, current: { true }, read: { bytes })
    XCTAssertNotNil(thumbnails.images[first])
    await thumbnails.load(
      newer, current: { false },
      read: {
        XCTFail("An obsolete item attempted to load a thumbnail")
        return bytes
      })
    XCTAssertNil(thumbnails.images[newer])
    thumbnails.invalidate()
    XCTAssertNil(thumbnails.images[first])
  }

  private func key(id: String) -> BrowserThumbnailKey {
    let server = URL(string: "https://example.test/install")!
    let root = server.appendingPathComponent("dav/spaces/example")
    let account = SavedAccount(
      id: "account", server: server, username: "fixture", displayName: "Example")
    let session = AccountSearchContext(account: account, generation: UUID())
    let space = CloudSpace(id: "space", name: "Example", davRoot: root, rootItemID: "root")
    let item = CloudItem(
      id: id, name: "photo.png", url: root.appendingPathComponent("photo.png"),
      isFolder: false, size: 80, modifiedAt: nil, etag: "\"v1\"")
    return BrowserThumbnailKey(
      FileActionsTarget(session: session, space: space, folder: root, item: item))
  }

  private func png() throws -> Data {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
      context.cgContext.setFillColor(UIColor.blue.cgColor)
      context.cgContext.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }
    return try XCTUnwrap(image.pngData())
  }
}
