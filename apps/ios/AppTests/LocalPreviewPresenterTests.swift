#if DEBUG
  import Foundation
  import QuickLook
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class LocalPreviewPresenterTests: XCTestCase {
    func testRealQuickLookAdmissionAcceptsValidatedLocalText() throws {
      let h = try LocalPreviewHarness(test: self)
      XCTAssertTrue(
        QLPreviewController.canPreview(
          LocalPreviewItem(url: try h.catalog.fileURL(for: h.record), title: h.record.item.name)))
      XCTAssertTrue(h.receipts.isEmpty)
    }

    func testOnlyVisibleCompletionRecordsOnceAndQuickDismissalKeepsAcceptedReceipt() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      XCTAssertTrue(h.receipts.isEmpty)
      XCTAssertFalse(h.store.recents.busy)
      h.driver.appeared()
      h.driver.appeared()
      XCTAssertEqual(h.receipts.count, 1)
      XCTAssertTrue(h.store.recents.busy)  // The receipt job is synchronously registered.
      try h.catalog.remove(h.record)
      h.driver.dismissed(h.presenter)
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.map(\.resourceID), [h.data.item.id])
      XCTAssertEqual(h.store.recents.entries.first?.openedAt, h.receipts.first?.presentedAt)
      XCTAssertTrue(h.store.recents.loaded)
    }

    func testAcceptedReceiptSurvivesDismissalWhileAnOlderJobBlocksTheQueue() async throws {
      let h = try LocalPreviewHarness(test: self)
      let gate = FavoritesGate<Bool>()
      defer { Task { await gate.release(true) } }
      let blocker = try XCTUnwrap(
        h.store.recents.enqueue(
          account: h.data.account, current: { true },
          operation: { _ in
            _ = await gate.value()
            try Task.checkCancellation()
            return true
          }))
      try await gate.entered()
      try h.begin()
      h.driver.appeared()
      h.driver.dismissed(h.presenter)
      XCTAssertEqual(h.receipts.count, 1)
      await gate.release(true)
      _ = await blocker.value
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.count, 1)
    }

    func testUnsupportedAndProtectedDataFailuresNeverPresentOrRecord() throws {
      let h = try LocalPreviewHarness(test: self)
      h.driver.protected = false
      XCTAssertThrowsError(try h.begin())
      XCTAssertEqual(h.resolutions, 0)
      h.driver.protected = true
      h.driver.supported = false
      XCTAssertThrowsError(try h.begin())
      XCTAssertTrue(h.driver.controllers.isEmpty)
      XCTAssertTrue(h.receipts.isEmpty)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: h.root.appendingPathComponent("Recents").path))
    }

    func testForeignAccountMetadataIsRejectedBeforeCatalogOrQuickLook() throws {
      let h = try LocalPreviewHarness(test: self)
      let foreign = OfflineRecord(
        accountID: UUID().uuidString, item: h.data.item, spaceID: h.data.space.id)
      XCTAssertThrowsError(try h.begin(record: foreign))
      let remote = CloudItem(
        id: h.data.item.id, name: h.data.item.name,
        url: URL(string: "https://foreign.example.invalid/dav/spaces/personal/Plan.txt")!,
        isFolder: false, size: 12, modifiedAt: nil, etag: "\"v1\"")
      XCTAssertThrowsError(
        try h.begin(
          record: OfflineRecord(accountID: h.data.accountID, item: remote, spaceID: h.data.space.id)
        ))
      XCTAssertEqual(h.resolutions, 0)
      XCTAssertTrue(h.driver.controllers.isEmpty)
      XCTAssertTrue(h.receipts.isEmpty)
    }

    func testCatalogOrProtectionFailureAtCompletionCreatesNoReceipt() throws {
      for lostFile in [false, true] {
        let h = try LocalPreviewHarness(test: self)
        try h.begin()
        if lostFile { try h.catalog.remove(h.record) } else { h.driver.protected = false }
        h.driver.appeared()
        XCTAssertTrue(h.receipts.isEmpty)
        XCTAssertGreaterThan(h.driver.dismissals, 0)
      }
    }

    func testCompletionWithoutActualPresentationCreatesNoReceipt() throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.completionWithoutAppearance()
      XCTAssertTrue(h.receipts.isEmpty)
      XCTAssertFalse(h.store.recents.busy)
    }

    func testDismissBeforeCompletionRejectsLateCallback() throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.dismissed(h.presenter)
      h.driver.appeared()
      XCTAssertTrue(h.receipts.isEmpty)
      XCTAssertFalse(h.store.recents.busy)
    }

    func testDataSourceLivesThroughDismissalAndInvalidationCoversRetiringController() throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      let controller = try XCTUnwrap(h.driver.controllers.first)
      XCTAssertEqual(controller.dataSource?.numberOfPreviewItems(in: controller), 1)
      h.presenter.previewControllerWillDismiss(controller)
      XCTAssertNotNil(controller.dataSource)
      // An interrupted interactive dismissal may leave this controller visible.
      h.presenter.invalidate()
      XCTAssertGreaterThan(h.driver.dismissals, 0)
      h.driver.appeared()
      XCTAssertTrue(h.receipts.isEmpty)
    }

    func testNormalPresenterWithoutMountedAnchorCannotCreateReceipt() throws {
      let h = try LocalPreviewHarness(test: self)
      let presenter = LocalPreviewPresenter()
      var receipts = 0
      XCTAssertThrowsError(
        try presenter.present(
          record: h.record, account: h.data.account,
          admission: UUID(), current: { true }, fileURL: { try h.catalog.fileURL(for: h.record) },
          onPresented: { _ in receipts += 1 }))
      XCTAssertEqual(receipts, 0)
    }

    func testUnmountedScopedHostNeverUsesDefaultPreviewRoute() throws {
      let h = try LocalPreviewHarness(test: self)
      let missingHost = LocalPreviewPresentationHost()
      var resolutions = 0
      XCTAssertThrowsError(
        try h.presenter.present(
          record: h.record, account: h.data.account,
          admission: UUID(), scopedHost: missingHost, current: { true },
          fileURL: {
            resolutions += 1
            return try h.catalog.fileURL(for: h.record)
          },
          onPresented: { _ in XCTFail("A missing host produced a receipt") }))
      XCTAssertEqual(resolutions, 0)
      XCTAssertTrue(h.driver.controllers.isEmpty)

      try h.begin()
      h.driver.appeared()
      XCTAssertEqual(h.receipts.count, 1)
    }

    func testReplacementPresentationCannotAcceptOldCompletion() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      try h.begin()
      h.driver.appeared(0)
      XCTAssertTrue(h.receipts.isEmpty)
      h.driver.appeared(1)
      XCTAssertEqual(h.receipts.count, 1)
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.count, 1)
    }

    func testAccountAwayAndBackRejectsAcceptedButNotYetExecutedReceipt() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.appeared()
      let receipt = try XCTUnwrap(h.receipts.first)
      let other = FavoritesHostData()
      h.store.adoptUITest(account: other.account, space: other.space, items: [])
      h.store.adoptUITest(account: h.data.account, space: h.data.space, items: [h.data.item])
      h.store.recordPreview(receipt)
      try await h.load()
      XCTAssertTrue(h.store.recents.entries.isEmpty)
      XCTAssertTrue(h.store.recents.loaded)
    }

    func testUnrelatedFilesNavigationDoesNotRevokePresentedPreview() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      await h.store.goBack()
      h.driver.appeared()
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.count, 1)
    }

    func testNormalSampleModeDeniesPreviewAndHistoryBeforeDisk() async throws {
      let h = try LocalPreviewHarness(test: self)
      h.store.adoptUITest(
        account: h.data.account, space: h.data.space, items: [h.data.item], sampleMode: true)
      XCTAssertThrowsError(try h.store.presentLocalPreview(h.record))
      try await h.load()
      XCTAssertFalse(h.store.recents.loaded)
      XCTAssertTrue(h.store.recents.entries.isEmpty)
      XCTAssertEqual(
        h.store.recents.failure, AccountRecentsError.sampleAccount.localizedDescription)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: h.root.appendingPathComponent("Recents").path))
    }
  }
#endif
