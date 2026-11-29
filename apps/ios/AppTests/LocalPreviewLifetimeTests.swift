#if DEBUG
  import Foundation
  import QuickLook
  import XCTest
  @testable import Raiun

  /// The controlled driver withholds terminal acknowledgement independently of
  /// cancellation. It is not a renderer; real UIKit lifetime is tested separately.
  @MainActor
  private final class DeferredPreviewDriver {
    var controllers: [QLPreviewController] = []
    var completions: [@MainActor @Sendable () -> Void] = []
    var dismissals: [Int: [@MainActor @Sendable () -> Void]] = [:]
    var requested: [Int] = []
    var onDismissalRequest: (@MainActor (Int) -> Void)?
    private var visible = Set<Int>()
    private var ended = Set<Int>()

    func presenter() -> LocalPreviewPresenter {
      LocalPreviewPresenter(
        testDriver: LocalPreviewTestDriver(
          protectedDataAvailable: { true }, canPreview: { _ in true },
          present: { controller, completion in
            self.controllers.append(controller)
            self.completions.append(completion)
          },
          visible: { controller in
            guard let index = self.controllers.firstIndex(where: { $0 === controller }) else {
              return false
            }
            return self.visible.contains(index)
          },
          dismiss: { controller, completion in
            guard let index = self.controllers.firstIndex(where: { $0 === controller }) else {
              return
            }
            self.requested.append(index)
            self.dismissals[index, default: []].append(completion)
            self.onDismissalRequest?(index)
          }))
    }

    func appeared(_ index: Int = 0) {
      if !ended.contains(index) { visible.insert(index) }
      completions[index]()
    }

    func finishDismissal(_ index: Int = 0) {
      visible.remove(index)
      ended.insert(index)
      for completion in dismissals[index] ?? [] { completion() }
    }

    func finishInteractive(_ presenter: LocalPreviewPresenter, index: Int = 0) {
      visible.remove(index)
      ended.insert(index)
      presenter.previewControllerDidDismiss(controllers[index])
    }
  }

  @MainActor
  final class LocalPreviewLifetimeTests: XCTestCase {
    func testProgrammaticDismissWaitsForActualAcknowledgementBeforeCleanup() async throws {
      let h = try LocalPreviewHarness(test: self)
      let driver = DeferredPreviewDriver()
      let presenter = driver.presenter()
      var finished = 0
      let lifetime = try begin(h, presenter: presenter, finished: { finished += 1 })
      driver.appeared()
      var cleaned = false
      let waiting = expectation(description: "Backing-file cleanup is waiting for dismissal")
      let cleanup = Task {
        waiting.fulfill()
        await lifetime.waitUntilFinished()
        try h.catalog.remove(h.record)
        cleaned = true
      }
      let waitResult = await XCTWaiter().fulfillment(of: [waiting], timeout: 3)
      XCTAssertEqual(waitResult, .completed)
      presenter.dismiss(lifetime)
      presenter.dismiss(lifetime)
      presenter.invalidate()
      XCTAssertEqual(driver.requested, [0])
      XCTAssertFalse(lifetime.isFinished)
      XCTAssertFalse(cleaned)
      XCTAssertEqual(finished, 0)
      XCTAssertNotNil(driver.controllers[0].dataSource)
      XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
      driver.finishDismissal()
      try await cleanup.value
      XCTAssertTrue(lifetime.isFinished)
      XCTAssertEqual(finished, 1)
      XCTAssertTrue(cleaned)
      XCTAssertNil(driver.controllers[0].dataSource)
      XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
      driver.finishDismissal()
      presenter.previewControllerDidDismiss(driver.controllers[0])
      XCTAssertEqual(finished, 1)
    }

    func testInteractiveWillDismissKeepsBackingUntilDidDismissAndSettlesMultipleWaiters()
      async throws
    {
      let h = try LocalPreviewHarness(test: self)
      let driver = DeferredPreviewDriver()
      let presenter = driver.presenter()
      var receipts = 0
      var finished = 0
      let lifetime = try begin(
        h, presenter: presenter, presented: { _ in receipts += 1 }, finished: { finished += 1 })
      driver.appeared()
      let waiting = expectation(description: "Both lifetime waiters started")
      waiting.expectedFulfillmentCount = 2
      let first = Task {
        waiting.fulfill()
        await lifetime.waitUntilFinished()
      }
      let second = Task {
        waiting.fulfill()
        await lifetime.waitUntilFinished()
      }
      let waitResult = await XCTWaiter().fulfillment(of: [waiting], timeout: 3)
      XCTAssertEqual(waitResult, .completed)
      presenter.previewControllerWillDismiss(driver.controllers[0])
      XCTAssertFalse(lifetime.isFinished)
      XCTAssertNotNil(driver.controllers[0].dataSource)
      XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
      driver.finishInteractive(presenter)
      await first.value
      await second.value
      await lifetime.waitUntilFinished()
      driver.appeared()  // Duplicate/late UIKit presentation completion is not a new receipt.
      driver.finishInteractive(presenter)
      XCTAssertEqual(receipts, 1)
      XCTAssertEqual(finished, 1)
      XCTAssertTrue(lifetime.isFinished)
    }

    func testDismissBeforeLatePresentationRejectsReceiptAndWaitsForTerminalDismissal() throws {
      let h = try LocalPreviewHarness(test: self)
      let driver = DeferredPreviewDriver()
      let presenter = driver.presenter()
      var receipts = 0
      var finished = 0
      let lifetime = try begin(
        h, presenter: presenter, presented: { _ in receipts += 1 }, finished: { finished += 1 })
      presenter.dismiss(lifetime)
      driver.appeared()
      XCTAssertEqual(receipts, 0)
      XCTAssertEqual(finished, 0)
      XCTAssertFalse(lifetime.isFinished)
      XCTAssertNotNil(driver.controllers[0].dataSource)
      driver.finishDismissal()
      XCTAssertTrue(lifetime.isFinished)
      XCTAssertEqual(finished, 1)
      driver.appeared()
      XCTAssertEqual(receipts, 0)
    }

    func testCancelledWaiterCannotAuthorizeEarlyByteCleanup() async throws {
      let h = try LocalPreviewHarness(test: self)
      let driver = DeferredPreviewDriver()
      let presenter = driver.presenter()
      let lifetime = try begin(h, presenter: presenter)
      driver.appeared()
      var returned = false
      let waiting = expectation(description: "Lifetime waiter started before cancellation")
      let waiter = Task {
        waiting.fulfill()
        await lifetime.waitUntilFinished()
        returned = true
      }
      let waitResult = await XCTWaiter().fulfillment(of: [waiting], timeout: 3)
      XCTAssertEqual(waitResult, .completed)
      waiter.cancel()
      await Task.yield()
      XCTAssertFalse(returned)
      presenter.dismiss(lifetime)
      XCTAssertFalse(lifetime.isFinished)
      XCTAssertFalse(returned)
      driver.finishDismissal()
      await waiter.value
      XCTAssertTrue(returned)
    }

    func testGlobalDrainAwaitsRetiringAndActiveControllersAndRejectsAdmissionDuringDrain()
      async throws
    {
      let h = try LocalPreviewHarness(test: self)
      let driver = DeferredPreviewDriver()
      let presenter = driver.presenter()
      let first = try begin(h, presenter: presenter)
      driver.appeared()
      presenter.previewControllerWillDismiss(driver.controllers[0])
      let second = try begin(h, presenter: presenter)
      driver.appeared(1)
      var returned = false
      let requested = expectation(description: "Drain requested active controller dismissal")
      driver.onDismissalRequest = { index in if index == 1 { requested.fulfill() } }
      let drain = Task {
        await presenter.invalidateAndWait()
        returned = true
      }
      let requestResult = await XCTWaiter().fulfillment(of: [requested], timeout: 3)
      XCTAssertEqual(requestResult, .completed)
      XCTAssertFalse(returned)
      XCTAssertThrowsError(try begin(h, presenter: presenter))
      XCTAssertEqual(driver.controllers.count, 2)
      XCTAssertEqual(driver.requested, [0, 1])
      driver.finishDismissal(0)
      await Task.yield()
      XCTAssertTrue(first.isFinished)
      XCTAssertFalse(second.isFinished)
      XCTAssertFalse(returned)
      driver.finishDismissal(1)
      await drain.value
      XCTAssertTrue(returned)
    }

    func testOldLifetimeCannotDismissOrFinishReplacement() throws {
      let h = try LocalPreviewHarness(test: self)
      let driver = DeferredPreviewDriver()
      let presenter = driver.presenter()
      let old = try begin(h, presenter: presenter)
      driver.appeared()
      let replacement = try begin(h, presenter: presenter)
      driver.appeared(1)
      presenter.dismiss(old)
      driver.finishDismissal(0)
      presenter.dismiss(old)
      XCTAssertEqual(driver.requested, [0])
      XCTAssertTrue(old.isFinished)
      XCTAssertFalse(replacement.isFinished)
      XCTAssertNotNil(driver.controllers[1].dataSource)
      XCTAssertNoThrow(try presenter.validate(replacement.id))
      presenter.dismiss(replacement)
      driver.finishDismissal(1)
      XCTAssertTrue(replacement.isFinished)
    }

    func testAdmissionFailureDoesNotInvokeFinishedCallback() throws {
      let h = try LocalPreviewHarness(test: self)
      let presenter = LocalPreviewPresenter()  // No mounted native host.
      var finished = 0
      XCTAssertThrowsError(try begin(h, presenter: presenter, finished: { finished += 1 }))
      XCTAssertEqual(finished, 0)
    }

    private func begin(
      _ h: LocalPreviewHarness, presenter: LocalPreviewPresenter,
      presented: @escaping @MainActor (LocalPreviewReceipt) -> Void = { _ in },
      finished: @escaping @MainActor () -> Void = {}
    ) throws -> LocalPreviewLifetime {
      try presenter.present(
        record: h.record, account: h.data.account, admission: h.store.recents.admissionTicket,
        current: { true }, fileURL: { try h.catalog.fileURL(for: h.record) },
        onPresented: presented, onFinished: finished)
    }
  }
#endif
