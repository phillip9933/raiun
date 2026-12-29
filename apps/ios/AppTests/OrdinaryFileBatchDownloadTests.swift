import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
private final class BatchDownloadDriver {
  var current = true
  var enqueued: [String] = []
  var cancelled: [String] = []
  var completions: [String: OrdinaryFileBatchDownload.Outcome] = [:]
  private var waiting: [String: CheckedContinuation<OrdinaryFileBatchDownload.Outcome, Never>] = [:]

  var driver: OrdinaryFileBatchDownload.Driver {
    .init(
      requireCurrent: { [self] in if !current { throw CancellationError() } },
      enqueue: { [self] item in
        enqueued.append(item.id)
        let id = UUID().uuidString
        return .init(
          id: id,
          wait: { [self] in
            if let result = completions[item.id] { return result }
            return await withCheckedContinuation { waiting[item.id] = $0 }
          },
          cancel: { [self] in
            cancelled.append(item.id)
            finish(item.id, .cancelled)
          })
      })
  }

  func finish(_ item: String, _ outcome: OrdinaryFileBatchDownload.Outcome) {
    completions[item] = outcome
    waiting.removeValue(forKey: item)?.resume(returning: outcome)
  }
}

@MainActor
private final class LateBatchPreparation {
  var entered = false
  var cancellations: [String] = []
  var outcome = OrdinaryFileBatchDownload.Outcome.saved
  private var held: CheckedContinuation<Void, Never>?
  func enqueue(_ item: CloudItem) async -> OrdinaryFileBatchDownload.Transfer? {
    entered = true
    await withCheckedContinuation { held = $0 }
    return .init(
      id: "owned", wait: { self.outcome },
      cancel: {
        self.cancellations.append("owned")
        self.outcome = .cancelled
      })
  }
  func release() {
    held?.resume()
    held = nil
  }
}

@MainActor
final class OrdinaryFileBatchDownloadTests: XCTestCase {
  func testOnlyOneFileRunsAtATimeAndCompletedCopiesRemainAfterCancel() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    backend.finish("one", .saved)
    try await wait { backend.enqueued == ["one", "two"] }
    batch.cancel()
    let result = await work.value
    XCTAssertEqual(result.outcomes, [.saved, .cancelled, .notStarted])
    XCTAssertEqual(backend.cancelled, ["two"])
    XCTAssertFalse(batch.running)
  }

  func testFailedTransferStopsWithoutStartingTheRemainingFiles() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    backend.finish("one", .failed)
    let result = await work.value
    XCTAssertEqual(result.outcomes, [.failed, .notStarted, .notStarted])
    XCTAssertTrue(backend.cancelled.isEmpty)
  }

  func testPublicationCleanupStopsBatchWithoutCountingTheSavedCopyAsFailed() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    backend.finish("one", .savedWithCleanupPending)
    let result = await work.value
    XCTAssertEqual(result.saved, 1)
    XCTAssertEqual(result.failed, 0)
    XCTAssertEqual(result.notStarted, 2)
    XCTAssertTrue(result.cleanupPending)
    XCTAssertFalse(result.publicationUncertain)
    XCTAssertEqual(backend.enqueued, ["one"])
  }

  func testUncertainPublicationStopsBatchWithoutCountingTheFileAsSaved() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    backend.finish("one", .publicationUncertain)
    let result = await work.value
    XCTAssertEqual(result.saved, 0)
    XCTAssertEqual(result.failed, 0)
    XCTAssertEqual(result.notStarted, 2)
    XCTAssertTrue(result.publicationUncertain)
    XCTAssertEqual(backend.enqueued, ["one"])
  }

  func testFolderRunCrossesBatchBoundaryAndCancelsOnlyTheActiveFile() async throws {
    let backend = BatchDownloadDriver()
    let download = OrdinaryFileBatchDownload()
    let items = folderFiles()
    for item in items.prefix(20) { backend.finish(item.id, .saved) }
    let work = try download.start(
      batches: [Array(items.prefix(20)), Array(items.dropFirst(20))], driver: backend.driver)
    try await wait { backend.enqueued.count == 21 }
    download.cancel()
    let result = await work.value
    XCTAssertEqual(result.saved, 20)
    XCTAssertEqual(result.cancelled, 1)
    XCTAssertEqual(result.notStarted, 1)
    XCTAssertEqual(backend.cancelled, [items[20].id])
    XCTAssertEqual(backend.enqueued, items.prefix(21).map(\.id))
  }

  func testLosingAccessWhileLastFileOfBatchSettlesPreventsNextBatch() async throws {
    let backend = BatchDownloadDriver()
    let download = OrdinaryFileBatchDownload()
    let items = folderFiles()
    for item in items.prefix(19) { backend.finish(item.id, .saved) }
    let work = try download.start(
      batches: [Array(items.prefix(20)), Array(items.dropFirst(20))], driver: backend.driver)
    try await wait { backend.enqueued.count == 20 }
    backend.current = false
    backend.finish(items[19].id, .saved)
    let result = await work.value
    XCTAssertEqual(result.saved, 20)
    XCTAssertEqual(result.notStarted, 2)
    XCTAssertEqual(backend.enqueued, items.prefix(20).map(\.id))
  }

  func testAuthorityChangeAfterFirstSuccessNeverEnqueuesTheNextFile() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    backend.current = false
    backend.finish("one", .saved)
    let result = await work.value
    XCTAssertEqual(backend.enqueued, ["one"])
    XCTAssertEqual(result.saved, 1)
    XCTAssertEqual(result.cancelled, 0)
    XCTAssertEqual(result.notStarted, 2)
  }

  func testBusyAndOverLimitCannotReplaceTheOwnedTransfer() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    XCTAssertThrowsError(try batch.start(items: files(), driver: backend.driver))
    batch.cancel()
    _ = await work.value
    XCTAssertEqual(backend.cancelled, ["one"])
    XCTAssertThrowsError(
      try batch.start(items: Array(repeating: files()[0], count: 21), driver: backend.driver))
    XCTAssertEqual(backend.enqueued, ["one"])
  }

  func testUnqueuedFileIsNotReportedAsSavedOrAdoptedForCancellation() async throws {
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(
      items: files(), driver: .init(requireCurrent: {}, enqueue: { _ in nil }))
    let result = await work.value
    XCTAssertEqual(result.saved, 0)
    XCTAssertEqual(result.notStarted, 3)
    batch.cancel()
  }

  func testOldBrowserCannotCancelOrClearANewerScopedReport() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let old = UUID()
    let newer = UUID()
    let work = try batch.start(items: files(), driver: backend.driver, scopeID: newer)
    try await wait { backend.enqueued == ["one"] }
    batch.cancel(scopeID: old)
    batch.clearReport(scopeID: old)
    XCTAssertTrue(backend.cancelled.isEmpty)
    XCTAssertEqual(batch.report?.scopeID, newer)
    batch.cancel(scopeID: newer)
    _ = await work.value
    batch.clearReport(scopeID: old)
    XCTAssertEqual(batch.report?.scopeID, newer)
    batch.clearReport(scopeID: newer)
    XCTAssertNil(batch.report)
  }

  func testCancellationDuringUncooperativePreparationCancelsOnlyTheLateOwnedTransfer() async throws
  {
    let preparation = LateBatchPreparation()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(
      items: files(), driver: .init(requireCurrent: {}, enqueue: { await preparation.enqueue($0) }))
    try await wait { preparation.entered }
    batch.cancel()
    XCTAssertTrue(batch.running, "The batch stays owned until preparation actually settles.")
    preparation.release()
    let result = await work.value
    XCTAssertEqual(preparation.cancellations, ["owned"])
    XCTAssertEqual(result.outcomes, [.cancelled, .notStarted, .notStarted])
  }

  func testCancellationCannotEraseASettledSuccessfulCopy() async throws {
    let backend = BatchDownloadDriver()
    let batch = OrdinaryFileBatchDownload()
    let work = try batch.start(items: files(), driver: backend.driver)
    try await wait { backend.enqueued == ["one"] }
    backend.finish("one", .saved)
    batch.cancel()
    let result = await work.value
    XCTAssertEqual(result.outcomes, [.saved, .notStarted, .notStarted])
    XCTAssertEqual(backend.enqueued, ["one"])
  }

  private func files() -> [CloudItem] {
    ["one", "two", "three"].map {
      CloudItem(
        id: $0, name: "Same name.txt", url: URL(string: "https://cloud.example.invalid/\($0).txt")!,
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    }
  }

  private func folderFiles() -> [CloudItem] {
    (0..<22).map {
      CloudItem(
        id: String($0), name: "\($0).txt",
        url: URL(string: "https://cloud.example.invalid/folder/\($0).txt")!,
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    }
  }

  private func wait(_ predicate: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !predicate() {
      guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(5))
    }
  }
}

#if DEBUG
  @MainActor
  final class OrdinaryFileBatchScopeTests: XCTestCase {
    func testFolderOfflineReviewRejectsAChangedRootAndWithdrawnOwnerScene() throws {
      let h = FileVersionsTestHarness()
      h.store.library.admit(h.account.id)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let url = h.space.davRoot.appendingPathComponent("Ordinary", isDirectory: true)
      let original = CloudItem(
        id: "folder", name: "Ordinary", url: url, isFolder: true,
        size: nil, modifiedAt: nil, etag: "\"original\"")
      let changed = CloudItem(
        id: "folder", name: "Ordinary", url: url, isFolder: true,
        size: nil, modifiedAt: nil, etag: "\"changed\"")
      h.store.publishRelocationItems([original], generation: h.store.contextGeneration)
      let first = try FolderOfflineDownloadAccess(item: original, store: h.store, scene: scene)
      XCTAssertNoThrow(try first.requireCurrent(in: h.store))
      h.store.publishRelocationItems([changed], generation: h.store.contextGeneration)
      XCTAssertThrowsError(try first.requireCurrent(in: h.store))

      let second = try FolderOfflineDownloadAccess(item: changed, store: h.store, scene: scene)
      _ = h.store.appLock.registerScene(state: .active, at: 0)
      h.store.appLock.sceneChanged(scene, to: .inactive, at: 1)
      XCTAssertThrowsError(try second.requireCurrent(in: h.store))
      h.store.appLock.sceneChanged(scene, to: .active, at: 2)
      XCTAssertThrowsError(try second.requireCurrent(in: h.store))
      XCTAssertTrue(h.store.library.transfers.isEmpty)
    }

    func testSceneRevisionAndReadmissionCannotReviveCapturedBatch() throws {
      let h = FileVersionsTestHarness()
      h.store.library.admit(h.account.id)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileBatchDownload([h.item], scene: scene)
      XCTAssertNoThrow(try scope.requireCurrent(in: h.store))
      h.store.appLock.sceneChanged(scene, to: .background, at: 1)
      _ = h.store.appLock.registerScene(state: .active, at: 1)
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
      h.store.appLock.sceneChanged(scene, to: .active, at: 2)
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
    }

    func testCapturedItemVersionAndBrowserGenerationAreNotReplacedByCurrentLookup() throws {
      let h = FileVersionsTestHarness()
      h.store.library.admit(h.account.id)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileBatchDownload([h.item], scene: scene)
      h.store.publishRelocationItems(
        [h.file(etag: "\"new\"")], generation: h.store.contextGeneration)
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: false)
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
    }

    func testCapturedScopeCannotBeReplayedForANewerOperation() async throws {
      let h = FileVersionsTestHarness()
      h.store.library.admit(h.account.id)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileBatchDownload([h.item], scene: scene)
      let batch = h.store.ordinaryFileDownloads
      let work = try batch.start(scope, store: h.store)
      batch.cancel(scopeID: scope.id)
      _ = await work.value
      XCTAssertThrowsError(try batch.start(scope, store: h.store))
      XCTAssertTrue(h.store.library.transfers.isEmpty)
    }

    func testRevokedAdmissionCannotAuthorizeAnotherBatchEvenWithSameVisibleMetadata() throws {
      let h = FileVersionsTestHarness()
      h.store.library.admit(h.account.id)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileBatchDownload([h.item], scene: scene)
      h.store.appLock.lock()
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
    }
  }
#endif
