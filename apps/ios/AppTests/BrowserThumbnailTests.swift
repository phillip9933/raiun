import RaiunCore
import UIKit
import XCTest

@testable import Raiun

@MainActor
final class BrowserThumbnailTests: XCTestCase {
  @MainActor private final class SuspendedReads {
    var started = 0
    private var finished: Data?
    var continuations: [CheckedContinuation<Data?, Never>] = []

    func read() async -> Data? {
      started += 1
      if let finished { return finished }
      return await withCheckedContinuation { continuations.append($0) }
    }

    func finish(_ data: Data) {
      finished = data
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

  func testReplacementLoadsAfterCanceledReadReleasesTheSameKey() async throws {
    let thumbnails = BrowserThumbnails()
    let reads = SuspendedReads()
    let key = key(id: "media")
    let bytes = try png()
    let old = Task {
      await thumbnails.load(
        key, current: { true },
        read: {
          let data = await reads.read()
          try Task.checkCancellation()
          return data
        })
    }
    await waitForRead(reads)
    old.cancel()

    var replacementReads = 0
    await thumbnails.load(
      key,
      current: {
        // Let the old task unwind only after the replacement enters load.
        Task { reads.finish(bytes) }
        return true
      },
      read: {
        replacementReads += 1
        return bytes
      })
    await old.value

    XCTAssertEqual(replacementReads, 1)
    XCTAssertNotNil(thumbnails.images[key])
  }

  func testOverlappingRequestReusesThumbnailPublishedByFirstRead() async throws {
    let thumbnails = BrowserThumbnails()
    let reads = SuspendedReads()
    let key = key(id: "media")
    let bytes = try png()
    let first = Task {
      await thumbnails.load(key, current: { true }, read: { await reads.read() })
    }
    await waitForRead(reads)

    await thumbnails.load(
      key,
      current: {
        Task { reads.finish(bytes) }
        return true
      },
      read: {
        XCTFail("The overlap must reuse the first thumbnail")
        return nil
      })
    await first.value
    XCTAssertNotNil(thumbnails.images[key])
  }

  func testSavedImageLoadsFirstAndIsInvisibleThroughReplacementOrRemovalKeys() async throws {
    let thumbnails = BrowserThumbnails()
    let target = target(id: "media")
    let saved = BrowserThumbnailKey(target, savedRecordID: UUID().uuidString)
    let replacement = BrowserThumbnailKey(target, savedRecordID: UUID().uuidString)
    let removed = BrowserThumbnailKey(target)
    let bytes = try png()

    await thumbnails.load(
      saved, current: { true }, readSaved: { bytes },
      read: {
        XCTFail("A valid admitted saved image must not request a server thumbnail")
        return nil
      })
    XCTAssertNotNil(thumbnails.images[saved])
    XCTAssertNil(thumbnails.images[replacement])
    XCTAssertNil(thumbnails.images[removed])

    await thumbnails.load(
      replacement, current: { true }, readSaved: { Data("unsupported".utf8) }, read: { bytes })
    XCTAssertNotNil(thumbnails.images[replacement], "Unsupported local images retain DAV fallback")
  }

  func testRevokedSavedVideoPosterIsNeverPublished() async throws {
    let thumbnails = BrowserThumbnails()
    let key = BrowserThumbnailKey(target(id: "clip"), savedRecordID: UUID().uuidString)
    let image = try XCTUnwrap(FileThumbnailImage.decode(png()))
    var current = true

    await thumbnails.load(
      key,
      current: { current },
      readSavedVideoPoster: {
        current = false
        return SavedVideoPoster(image: image, duration: 5)
      },
      read: {
        XCTFail("A revoked saved poster must not fall through to DAV")
        return nil
      })

    XCTAssertNil(thumbnails.images[key])
    XCTAssertNil(thumbnails.videoDurations[key])
  }

  func testAvailableSavedVideoPosterAvoidsTheServerThumbnailRead() async throws {
    let thumbnails = BrowserThumbnails()
    let key = BrowserThumbnailKey(target(id: "clip"), savedRecordID: UUID().uuidString)
    let image = try XCTUnwrap(FileThumbnailImage.decode(png()))

    await thumbnails.load(
      key,
      current: { true },
      readSavedVideoPoster: { SavedVideoPoster(image: image, duration: 72) },
      readSaved: {
        XCTFail("A decoded video poster must not be replaced with a still image")
        return nil
      },
      read: {
        XCTFail("A valid saved video poster must not request a DAV thumbnail")
        return nil
      })

    XCTAssertNotNil(thumbnails.images[key])
    XCTAssertEqual(thumbnails.videoDurations[key], 72)
    thumbnails.invalidate()
    XCTAssertTrue(thumbnails.videoDurations.isEmpty)
  }

  func testCloudVideoPosterRunsOnlyWhenTheServerReportsNoThumbnail() async throws {
    let thumbnails = BrowserThumbnails()
    let server = key(id: "server")
    let failure = key(id: "failure")
    let fallback = key(id: "fallback")
    let bytes = try png()
    let image = try XCTUnwrap(FileThumbnailImage.decode(bytes))
    await thumbnails.load(
      server, current: { true },
      readCloudVideoPoster: {
        XCTFail("An available DAV thumbnail should avoid cloud video bytes")
        return nil
      }, read: { bytes })
    await thumbnails.load(
      failure, current: { true },
      readCloudVideoPoster: {
        XCTFail("A DAV access error should not trigger a cloud video request")
        return nil
      }, read: { throw CloudError.http(403) })
    await thumbnails.load(
      fallback, current: { true }, readCloudVideoPoster: { image }, read: { nil })

    XCTAssertNotNil(thumbnails.images[server])
    XCTAssertNil(thumbnails.images[failure])
    XCTAssertNotNil(thumbnails.images[fallback])
    XCTAssertNil(thumbnails.videoDurations[fallback])
  }

  func testInvalidatingTheBrowserDropsACloudPosterAlreadyInFlight() async throws {
    let thumbnails = BrowserThumbnails()
    let target = key(id: "clip")
    let reads = SuspendedReads()
    let bytes = try png()
    let task = Task {
      await thumbnails.load(
        target, current: { true },
        readCloudVideoPoster: { await reads.read().flatMap(FileThumbnailImage.decode) },
        read: { nil })
    }
    await waitForRead(reads)
    thumbnails.invalidate()
    reads.finish(bytes)
    await task.value
    XCTAssertNil(thumbnails.images[target])
  }

  func testServerThumbnailRejectsOversizedDimensionsWithoutRelaxingSavedPhotoPolicy() async throws {
    let thumbnails = BrowserThumbnails()
    let server = key(id: "server")
    let saved = key(id: "saved")
    let bytes = try png(width: 513)
    await thumbnails.load(server, current: { true }, read: { bytes })
    XCTAssertNil(thumbnails.images[server])
    await thumbnails.load(
      saved, current: { true }, readSaved: { bytes },
      read: {
        XCTFail("An admitted saved photo should downsample locally")
        return nil
      })
    let image = try XCTUnwrap(thumbnails.images[saved])
    XCTAssertLessThanOrEqual(image.width, 512)
  }

  func testRemovingOrReplacingSavedRecordDiscardsInflightRead() async throws {
    for replacement in [nil, UUID().uuidString] {
      let thumbnails = BrowserThumbnails()
      let reads = SuspendedReads()
      let id = UUID().uuidString
      let saved = BrowserThumbnailKey(target(id: "media"), savedRecordID: id)
      let bytes = try png()
      var projectedRecord: String? = id
      let task = Task {
        await thumbnails.load(
          saved, current: { projectedRecord == id }, readSaved: { await reads.read() },
          read: {
            XCTFail("An obsolete saved read must not request a server thumbnail")
            return nil
          })
      }
      await waitForRead(reads)
      projectedRecord = replacement
      reads.finish(bytes)
      await task.value
      XCTAssertNil(thumbnails.images[saved])
    }
  }

  #if DEBUG
    func testSealingAppLockDiscardsInflightSavedThumbnailAndBlocksNewRead() async throws {
      let lock = AppLockController.hostedReadyDisabled()
      let admission = try lock.captureAdmission()
      let thumbnails = BrowserThumbnails()
      let reads = SuspendedReads()
      let saved = BrowserThumbnailKey(target(id: "media"), savedRecordID: UUID().uuidString)
      let bytes = try png()
      let task = Task {
        await thumbnails.load(
          saved, current: { lock.accepts(admission) }, readSaved: { await reads.read() },
          read: {
            XCTFail("A sealed browser must not request a server thumbnail")
            return nil
          })
      }
      await waitForRead(reads)
      lock.lock()
      reads.finish(bytes)
      await task.value
      XCTAssertNil(thumbnails.images[saved])
      await thumbnails.load(
        saved, current: { lock.accepts(admission) },
        readSaved: {
          XCTFail("A sealed browser must not read a saved image")
          return bytes
        }, read: { nil })
    }
  #endif

  private func waitForRead(_ reads: SuspendedReads) async {
    for _ in 0..<250 {
      if reads.started == 1 { return }
      try? await Task.sleep(for: .milliseconds(2))
    }
    XCTFail("The thumbnail read did not start")
  }

  private func key(id: String) -> BrowserThumbnailKey {
    BrowserThumbnailKey(target(id: id))
  }

  private func target(id: String) -> FileActionsTarget {
    let server = URL(string: "https://example.test/install")!
    let root = server.appendingPathComponent("dav/spaces/example")
    let account = SavedAccount(
      id: "account", server: server, username: "fixture", displayName: "Example")
    let session = AccountSearchContext(account: account, generation: UUID())
    let space = CloudSpace(id: "space", name: "Example", davRoot: root, rootItemID: "root")
    let item = CloudItem(
      id: id, name: "photo.png", url: root.appendingPathComponent("photo.png"),
      isFolder: false, size: 80, modifiedAt: nil, etag: "\"v1\"")
    return FileActionsTarget(session: session, space: space, folder: root, item: item)
  }

  private func png(width: CGFloat = 4) throws -> Data {
    let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: 4)).image { context in
      context.cgContext.setFillColor(UIColor.blue.cgColor)
      context.cgContext.fill(CGRect(x: 0, y: 0, width: width, height: 4))
    }
    return try XCTUnwrap(image.pngData())
  }
}
