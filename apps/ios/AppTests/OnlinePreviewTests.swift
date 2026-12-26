#if DEBUG
  import Foundation
  import QuickLook
  import RaiunCore
  import XCTest

  @testable import Raiun

  private actor OnlinePreviewBytes: FileDownloadTransport {
    let held: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var started = false
    init(held: Bool = false) { self.held = held }
    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200, headers: ["ETag": "\"v1\"", "Content-Length": "12"]))
      started = true
      if held { await withCheckedContinuation { continuation = $0 } }
      try await consume(Data("hello world\n".utf8))
    }
    func release() {
      continuation?.resume()
      continuation = nil
    }
  }

  @MainActor
  private final class OnlineCredentialGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<AccessCredential, Never>?
    func token() async -> AccessCredential {
      entered = true
      return await withCheckedContinuation { continuation = $0 }
    }
    func release() {
      continuation?.resume(returning: .bearer("synthetic"))
      continuation = nil
    }
  }

  @MainActor
  private final class OnlineViewerDriver {
    var supported = true
    private(set) var url: URL?
    private(set) var controller: QLPreviewController?
    private var completion: (@MainActor @Sendable () -> Void)?
    private var dismissal: (@MainActor @Sendable () -> Void)?
    private var visible = false
    private(set) var dismissalRequested = false
    func presenter() -> LocalPreviewPresenter {
      LocalPreviewPresenter(
        testDriver: LocalPreviewTestDriver(
          protectedDataAvailable: { true }, canPreview: { _ in self.supported },
          present: { controller, completion in
            self.controller = controller
            self.completion = completion
            self.url =
              controller.dataSource?.previewController(controller, previewItemAt: 0).previewItemURL
          }, visible: { _ in self.visible },
          dismiss: { _, completion in
            self.dismissalRequested = true
            self.dismissal = completion
          }))
    }
    func appear() {
      visible = true
      completion?()
    }
    func finishDismissal() {
      visible = false
      dismissal?()
      dismissal = nil
    }
  }

  @MainActor
  private final class OnlineHarness {
    let data = FavoritesHostData()
    let root: URL
    let library: FileLibrary
    let files: PreviewFiles
    let model: OnlinePreviewModel
    let driver = OnlineViewerDriver()
    let backend: OnlinePreviewBytes
    let presenter: LocalPreviewPresenter
    var current = true
    var accountCurrent = true
    var authorizationCalls = 0
    var requestCalls = 0
    var receipts = 0
    var gate: OnlineCredentialGate?

    init(test: XCTestCase, held: Bool = false, model: OnlinePreviewModel? = nil) throws {
      self.model = model ?? OnlinePreviewModel()
      root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "online-preview-\(UUID().uuidString)", isDirectory: true
      ).resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      files = try PreviewFiles(root: root)
      library = FileLibrary(storageRoot: root)
      backend = OnlinePreviewBytes(held: held)
      presenter = driver.presenter()
      library.admit(data.accountID)
      let root = root
      let model = self.model
      let driver = driver
      let backend = backend
      test.addTeardownBlock { [weak self] in
        await backend.release()
        await MainActor.run {
          self?.gate?.release()
          model.cancel()
          driver.finishDismissal()
        }
        await model.drain()
        try FileManager.default.removeItem(at: root)
      }
    }
    var target: OnlinePreviewTarget {
      OnlinePreviewTarget(
        session: AccountSearchContext(account: data.account, generation: UUID()), item: data.item,
        space: data.space, folder: data.space.davRoot)
    }
    var services: OnlinePreviewServices {
      OnlinePreviewServices(
        files: files,
        authorization: {
          self.authorizationCalls += 1
          if let gate = self.gate { return await gate.token() }
          return .bearer("synthetic")
        },
        checkedRequest: { item, space, credential in
          self.requestCalls += 1
          return try OpenCloudClient(account: self.data.cloud).downloadRequest(
            for: item, in: space, credential: credential)
        }, downloader: FileDownloader(transport: backend), presenter: presenter)
    }
    func start(canRetry: Bool = false) throws {
      try model.start(
        target: target, library: library, admission: UUID(), canRetry: canRetry,
        current: { self.current },
        accountCurrent: { self.accountCurrent }, services: { self.services },
        onPresented: { _ in self.receipts += 1 })
    }
    func noDurableSave() throws {
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertTrue(library.offline.isEmpty)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("transfers.json").path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("Offline").path))
    }
  }

  @MainActor
  final class OnlinePreviewTests: XCTestCase {
    func testImmediateCancellationSeesRegisteredTaskBeforeCredentialOrFileEffects() async throws {
      let h = try OnlineHarness(test: self)
      try h.start()
      await h.library.cancelAll(accountID: h.data.accountID)
      XCTAssertEqual(h.authorizationCalls, 0)
      XCTAssertEqual(h.requestCalls, 0)
      XCTAssertFalse(h.model.busy)
      XCTAssertFalse(h.model.preparing)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: h.root.path).isEmpty)
      try h.noDurableSave()
    }

    func testLockBeforeFirstTaskTurnFinishesWithoutCredentialOrFileEffects() async throws {
      let h = try OnlineHarness(test: self)
      try h.start()
      XCTAssertTrue(h.model.busy)
      XCTAssertTrue(h.model.preparing)
      h.library.accessController.lock()
      let drain = h.library.sealForAppLock()
      XCTAssertTrue(h.model.busy)
      await drain.wait()
      XCTAssertFalse(h.model.busy)
      XCTAssertFalse(h.model.preparing)
      XCTAssertEqual(h.authorizationCalls, 0)
      XCTAssertEqual(h.requestCalls, 0)
      XCTAssertEqual(h.receipts, 0)
      XCTAssertNil(h.driver.url)
      XCTAssertFalse(h.model.cleanupRequired)
      XCTAssertThrowsError(try h.start())
      XCTAssertFalse(h.model.busy)
      XCTAssertFalse(h.model.preparing)
      XCTAssertEqual(h.authorizationCalls, 0)
      XCTAssertEqual(h.requestCalls, 0)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: h.root.path).isEmpty)
      try h.noDurableSave()
    }

    func testAccountTaskRegistersBeforeCredentialsAndRemovalAwaitsLateCredential() async throws {
      let h = try OnlineHarness(test: self)
      let gate = OnlineCredentialGate()
      h.gate = gate
      try h.start()
      XCTAssertTrue(h.model.busy)
      XCTAssertEqual(h.authorizationCalls, 0)
      try await wait { gate.entered }
      var removed = false
      let removal = Task {
        await h.library.cancelAll(accountID: h.data.accountID)
        removed = true
      }
      try await wait { !h.library.isAccountAdmitted(h.data.accountID) }
      XCTAssertFalse(removed)
      gate.release()
      await removal.value
      XCTAssertTrue(removed)
      XCTAssertEqual(h.requestCalls, 0)
      XCTAssertFalse(h.model.busy)
      XCTAssertNil(h.driver.url)
      try h.noDurableSave()
    }

    func testNoncooperativeBodyIsAwaitedAndNeverPresentsAfterCancellation() async throws {
      let h = try OnlineHarness(test: self, held: true)
      try h.start()
      try await wait { await h.backend.started }
      var removed = false
      let removal = Task {
        await h.library.cancelAll(accountID: h.data.accountID)
        removed = true
      }
      try await wait { !h.library.isAccountAdmitted(h.data.accountID) }
      XCTAssertFalse(removed)
      await h.backend.release()
      await removal.value
      XCTAssertNil(h.driver.url)
      XCTAssertEqual(h.receipts, 0)
      XCTAssertFalse(h.model.cleanupRequired)
      XCTAssertEqual(try h.files.cleanupOrphans(accountID: h.data.accountID).removed, 0)
      try h.noDurableSave()
    }

    func testAcceptedPresentationKeepsBytesUntilActualDismissalAndThenCleans() async throws {
      let h = try OnlineHarness(test: self)
      try h.start()
      try await wait { h.driver.url != nil }
      let url = try XCTUnwrap(h.driver.url)
      XCTAssertEqual(try Data(contentsOf: url), Data("hello world\n".utf8))
      XCTAssertEqual(h.receipts, 0)
      h.driver.appear()
      XCTAssertEqual(h.receipts, 1)
      h.current = false
      h.model.browserContextChanged()
      XCTAssertFalse(h.driver.dismissalRequested)
      try h.noDurableSave()
      h.model.cancel()
      XCTAssertTrue(h.driver.dismissalRequested)
      XCTAssertTrue(h.model.busy)
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
      h.driver.finishDismissal()
      await h.model.drain()
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
      XCTAssertEqual(h.receipts, 1)
      XCTAssertFalse(h.model.cleanupRequired)
    }

    func testRemovalCancelsExactLifetimeAndWaitsForDismissalBeforeDeletingBytes() async throws {
      let h = try OnlineHarness(test: self)
      try h.start()
      try await wait { h.driver.url != nil }
      h.driver.appear()
      let url = try XCTUnwrap(h.driver.url)
      var removed = false
      h.accountCurrent = false
      let removal = Task {
        await h.library.cancelAll(accountID: h.data.accountID)
        removed = true
      }
      try await wait { h.driver.dismissalRequested }
      XCTAssertFalse(removed)
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
      h.driver.finishDismissal()
      await removal.value
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
      XCTAssertFalse(h.model.busy)
      try h.noDurableSave()
    }

    func testNavigationBeforeReceiptRevokesLateCompletionAndWaitsForCleanup() async throws {
      let h = try OnlineHarness(test: self)
      try h.start()
      try await wait { h.driver.url != nil }
      let url = try XCTUnwrap(h.driver.url)
      h.current = false
      h.model.browserContextChanged()
      h.current = true  // Returning to the same folder does not revive the cancelled ticket.
      h.driver.appear()
      XCTAssertEqual(h.receipts, 0)
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
      h.driver.finishDismissal()
      await h.model.drain()
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCleanupFailureRetainsExactLeaseAndBlocksAnotherPreviewUntilRetry() async throws {
      let h = try OnlineHarness(test: self)
      try h.start()
      try await wait { h.driver.url != nil }
      let url = try XCTUnwrap(h.driver.url)
      h.driver.appear()
      let obstruction = url.deletingLastPathComponent().appendingPathComponent("unknown")
      try Data().write(to: obstruction)
      h.model.cancel()
      h.driver.finishDismissal()
      await h.model.drain()
      h.model.dismissFailure()
      h.model.browserContextChanged()
      XCTAssertTrue(h.model.cleanupRequired)
      XCTAssertNotNil(h.model.failure)
      XCTAssertThrowsError(try h.start()) {
        XCTAssertEqual($0 as? OnlinePreviewError, .busy)
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
      h.model.retryCleanup()
      XCTAssertTrue(h.model.cleanupRequired)
      try FileManager.default.removeItem(at: obstruction)
      h.model.retryCleanup()
      XCTAssertFalse(h.model.cleanupRequired)
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
      try h.noDurableSave()
    }

    func testLockedRecoveryRetriesOnlyTheFailedLeaseBeforeReadmission() async throws {
      let lock = try AppLockHostedHarness(self, enabled: true)
      await lock.store.restore()
      let h = try OnlineHarness(test: self, model: lock.store.onlinePreview)
      try h.start()
      try await wait { h.driver.url != nil }
      let url = try XCTUnwrap(h.driver.url)
      h.driver.appear()
      let obstruction = url.deletingLastPathComponent().appendingPathComponent("unknown")
      try Data().write(to: obstruction)
      h.model.cancel()
      h.driver.finishDismissal()
      await h.model.drain()
      XCTAssertTrue(h.model.cleanupRequired)

      lock.access.requestUnlock(from: lock.scene)
      try lock.succeed()
      await lock.access.waitForReadmission()
      XCTAssertEqual(lock.access.phase, .blocked)
      XCTAssertThrowsError(try lock.access.captureAdmission())
      XCTAssertTrue(h.model.cleanupRequired)
      XCTAssertTrue(FileManager.default.fileExists(atPath: obstruction.path))

      try FileManager.default.removeItem(at: obstruction)
      await lock.access.retryPreparation()
      XCTAssertFalse(h.model.cleanupRequired)
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
      XCTAssertTrue(lock.store.contentIsReady)
      XCTAssertNoThrow(try lock.access.captureAdmission())
      try h.noDurableSave()
    }

    func testRetryTargetExpiresWithBrowserAndNeverTurnsHistoricalFailureIntoCurrentFile()
      async throws
    {
      let h = try OnlineHarness(test: self)
      h.driver.supported = false
      try h.start(canRetry: true)
      try await wait { !h.model.busy }
      XCTAssertEqual(h.model.retryTarget?.item, h.data.item)
      h.model.browserContextChanged()
      XCTAssertNil(h.model.retryTarget)
      XCTAssertNil(h.model.failure)
      try h.start()
      try await wait { !h.model.busy }
      XCTAssertNil(h.model.retryTarget)
      XCTAssertNotNil(h.model.failure)
      h.model.dismissFailure()
      XCTAssertNil(h.model.failure)
      try h.noDurableSave()
    }

    func testUnsupportedPresentationHasNoReceiptAndRemovesPreparedFile() async throws {
      let h = try OnlineHarness(test: self)
      h.driver.supported = false
      try h.start()
      try await wait { !h.model.busy }
      XCTAssertEqual(h.receipts, 0)
      XCTAssertNotNil(h.model.failure)
      XCTAssertEqual(try h.files.cleanupOrphans(accountID: h.data.accountID).removed, 0)
      try h.noDurableSave()
    }

    func testSampleAndInvalidMetadataStopBeforeServicesOrHistory() async throws {
      let store = AppStore()
      let data = FavoritesHostData()
      store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: true)
      store.preview(data.item)
      XCTAssertEqual(
        store.onlinePreview.failure, OnlinePreviewError.sampleAccount.localizedDescription)
      XCTAssertFalse(store.onlinePreview.busy)
      XCTAssertTrue(store.library.transfers.isEmpty)
      XCTAssertTrue(store.library.offline.isEmpty)
      let sizes: [Int64?] = [nil, -1, PreviewFiles.maximumBytes + 1]
      for size in sizes {
        let item = CloudItem(
          id: data.item.id, name: data.item.name, url: data.item.url,
          isFolder: false, size: size, modifiedAt: nil, etag: "\"v1\"")
        XCTAssertThrowsError(try OnlinePreviewModel.validate(item))
      }
      let tags: [String?] = [nil, "", "W/\"v1\""]
      for etag in tags {
        let item = CloudItem(
          id: data.item.id, name: data.item.name, url: data.item.url,
          isFolder: false, size: 12, modifiedAt: nil, etag: etag)
        XCTAssertThrowsError(try OnlinePreviewModel.validate(item))
      }
    }

    func testTemporaryPreviewCleanupPreservesAnExistingOfflineCopy() async throws {
      let h = try OnlineHarness(test: self)
      let catalog = OfflineCatalog(
        root: h.root.appendingPathComponent("Offline", isDirectory: true))
      let record = OfflineRecord(
        accountID: h.data.accountID, item: h.data.item, spaceID: h.data.space.id)
      let pending = try catalog.stagingURL(for: record)
      try Data("hello world\n".utf8).write(to: pending, options: .completeFileProtection)
      let original = try catalog.commit(record, downloadedFile: pending)
      try h.start()
      try await wait { h.driver.url != nil }
      h.driver.appear()
      h.model.cancel()
      h.driver.finishDismissal()
      await h.model.drain()
      XCTAssertEqual(try Data(contentsOf: original), Data("hello world\n".utf8))
      XCTAssertEqual(try catalog.read(accountID: h.data.accountID).count, 1)
      XCTAssertTrue(h.library.transfers.isEmpty)
    }

    func testManualClearProtectsActivePreviewAndOtherAccounts() async throws {
      let h = try OnlineHarness(test: self)
      let other = UUID().uuidString.lowercased()
      let untouched = try h.files.reserve(accountID: other, name: "other.txt", expectedLength: 0)
      try h.start()
      try await wait { h.driver.url != nil }
      h.driver.appear()
      let url = try XCTUnwrap(h.driver.url)
      XCTAssertThrowsError(
        try h.model.clearUnusedPreviews(accountID: h.data.accountID, files: h.files))
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
      h.model.cancel()
      h.driver.finishDismissal()
      await h.model.drain()
      _ = try h.files.reserve(accountID: h.data.accountID, name: "stale.txt", expectedLength: 0)
      let result = try h.model.clearUnusedPreviews(accountID: h.data.accountID, files: h.files)
      XCTAssertEqual(result.removed, 1)
      XCTAssertFalse(result.more)
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: untouched.destination.deletingLastPathComponent().path))
      try h.files.discard(untouched)
      XCTAssertEqual(
        try h.model.clearUnusedPreviews(accountID: h.data.accountID, files: h.files).removed, 0)
    }

    func testStartupOrphanCleanupDoesNotTombstoneAndJournalRemovalDoes() throws {
      let h = try OnlineHarness(test: self)
      _ = try h.files.reserve(
        accountID: h.data.accountID, name: "interrupted.txt", expectedLength: 0)
      try FileLibraryDisk.cleanupPreviews(accountID: h.data.accountID, root: h.root)
      let next = try h.files.reserve(
        accountID: h.data.accountID, name: "new.txt", expectedLength: 0)
      try h.files.discard(next)
      try FileLibraryDisk.cleanupPreviews(accountID: h.data.accountID, root: h.root, removing: true)
      XCTAssertThrowsError(
        try h.files.reserve(accountID: h.data.accountID, name: "late.txt", expectedLength: 0))
    }

    private func wait(_ condition: @escaping @MainActor () async -> Bool) async throws {
      let deadline = ContinuousClock.now.advanced(by: .seconds(5))
      while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw CloudError.network }
        try await Task.sleep(for: .milliseconds(10))
      }
    }
  }
#endif
