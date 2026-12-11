#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class AccountRecentsTests: XCTestCase {
    func testCollectionSortPreservesDefaultHistoryAndKeepsNameTiesStable() {
      let entries = [
        (id: 3, name: "Note 10.txt"), (id: 2, name: "Note 2.txt"),
        (id: 1, name: "Note 2.txt"),
      ]
      XCTAssertEqual(
        RecentsCollectionSort.dateOpened.ordered(entries, ascending: false, name: { $0.name })
          .map { $0.id }, [3, 2, 1])
      XCTAssertEqual(
        RecentsCollectionSort.dateOpened.ordered(entries, ascending: true, name: { $0.name })
          .map { $0.id }, [1, 2, 3])
      XCTAssertEqual(
        RecentsCollectionSort.name.ordered(entries, ascending: true, name: { $0.name })
          .map { $0.id }, [2, 1, 3])
      XCTAssertEqual(
        RecentsCollectionSort.name.ordered(entries, ascending: false, name: { $0.name })
          .map { $0.id }, [3, 2, 1])
      XCTAssertEqual(entries.map { $0.id }, [3, 2, 1])
    }

    func testFailedReadKeepsExistingRowsButDoesNotClaimAnEmptyLoadedList() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.appeared()
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.count, 1)
      let file = h.root.appendingPathComponent(
        "Recents/\(h.data.accountID.lowercased())/recents.json")
      try Data("malformed".utf8).write(to: file, options: [.atomic, .completeFileProtection])
      try await h.load()
      XCTAssertFalse(h.store.recents.loaded)
      XCTAssertEqual(h.store.recents.entries.count, 1)
      XCTAssertNotNil(h.store.recents.failure)
    }

    func testForgetOnlyChangesHistoryAndLeavesOfflineFileAvailable() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.appeared()
      try await h.load()
      let locator = try XCTUnwrap(h.store.recents.entries.first)
      let context = try XCTUnwrap(h.store.recentContext())
      await h.store.forgetRecent(locator, context: context)
      XCTAssertTrue(h.store.recents.entries.isEmpty)
      XCTAssertTrue(h.store.recents.loaded)
      XCTAssertEqual(try h.catalog.fileURL(for: h.record), h.url)
      let restored = try await h.disk.read(account: h.data.cloud)
      XCTAssertTrue(restored.isEmpty)
    }

    func testCancelledNewestJobDoesNotLoseOlderTaskFromRemovalDrain() async throws {
      let h = try LocalPreviewHarness(test: self)
      let gate = FavoritesGate<Bool>()
      defer { Task { await gate.release(true) } }
      let older = try XCTUnwrap(
        h.store.recents.enqueue(
          account: h.data.account, current: { true },
          operation: { _ in
            _ = await gate.value()
            try Task.checkCancellation()
            return true
          }))
      try await gate.entered()
      var newerEntered = false
      let newer = try XCTUnwrap(
        h.store.recents.enqueue(
          account: h.data.account, current: { true },
          operation: { _ in
            newerEntered = true
            return true
          }))
      newer.cancel()
      let entered = expectation(description: "Drain entered")
      let drained = expectation(description: "Drain finished")
      let removal = Task {
        entered.fulfill()
        await h.store.drainRecents()
        drained.fulfill()
      }
      let started = await XCTWaiter().fulfillment(of: [entered], timeout: 5)
      XCTAssertEqual(started, .completed)
      XCTAssertFalse(newerEntered)
      await gate.release(true)
      await removal.value
      let finished = await XCTWaiter().fulfillment(of: [drained], timeout: 5)
      XCTAssertEqual(finished, .completed)
      let oldResult = await older.value
      let newResult = await newer.value
      XCTAssertFalse(oldResult)
      XCTAssertFalse(newResult)
      XCTAssertFalse(newerEntered)
      XCTAssertFalse(h.store.recents.busy)
      XCTAssertFalse(h.store.recents.loaded)
      // Draining alone must not permanently remove an account before journal intent.
      let request = LocalPreviewRequest(account: h.data.account, record: h.record, url: h.url)
      _ = try await h.disk.record(
        account: request.cloud, record: request.record, presentedAt: Date())
    }

    func testCancelledSheetLoadDoesNotCancelAnAcceptedPreviewReceipt() async throws {
      let h = try LocalPreviewHarness(test: self)
      let gate = FavoritesGate<Bool>()
      defer { Task { await gate.release(true) } }
      let blocker = try XCTUnwrap(
        h.store.recents.enqueue(
          account: h.data.account, current: { true },
          operation: { _ in
            _ = await gate.value()
            return true
          }))
      try await gate.entered()
      try h.begin()
      h.driver.appeared()
      let context = try XCTUnwrap(h.store.recentContext())
      let queued = expectation(description: "Sheet read queued behind accepted receipt")
      let observer = h.store.recents.$busy.dropFirst().sink { if $0 { queued.fulfill() } }
      let sheet = Task { await h.store.loadRecents(context: context) }
      let entered = await XCTWaiter().fulfillment(of: [queued], timeout: 5)
      observer.cancel()
      XCTAssertEqual(entered, .completed)
      sheet.cancel()
      await gate.release(true)
      _ = await blocker.value
      await sheet.value
      try await h.load()
      XCTAssertEqual(h.store.recents.entries.count, 1)
    }

    func testLateHydrationCannotRestoreDepartedBrowserLocation() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.appeared()
      try await h.load()
      let snapshot = try await h.data.snapshot()
      let location = try await h.data.location(try XCTUnwrap(snapshot.locators.first))
      let gate = FavoritesGate<SearchLocation>()
      defer { Task { await gate.release(location) } }
      h.store.recents.installTestServices(
        RecentsServices(
          disk: h.disk, authorization: { .bearer("fixture-only") },
          resolve: { _, _ in await gate.value() }))
      let locator = try XCTUnwrap(h.store.recents.entries.first)
      let context = try XCTUnwrap(h.store.recentContext())
      let show = Task { await h.store.showRecent(locator, context: context) }
      try await gate.entered()
      await h.store.goBack()
      await gate.release(location)
      let shown = await show.value
      XCTAssertFalse(shown)
      XCTAssertNil(h.store.selectedSpace)
      XCTAssertTrue(h.store.items.isEmpty)
    }

    func testPrepareRecentOpenPublishesVerifiedCurrentTargetOnce() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.appeared()
      try await h.load()
      let locator = try XCTUnwrap(h.store.recents.entries.first)
      let scene = h.store.appLock.registerScene(
        state: .active, at: ProcessInfo.processInfo.systemUptime)
      let context = try XCTUnwrap(h.store.recentContext())
      let location = recentLocation(h)
      h.store.recents.installTestServices(
        RecentsServices(
          disk: h.disk, authorization: { .bearer("fixture-only") },
          resolve: { _, _ in location }))

      var accepted: [RecentFileOpenRequest] = []
      await h.store.prepareRecentOpen(locator, context: context, scene: scene) {
        accepted.append($0)
      }

      XCTAssertEqual(accepted.count, 1)
      let request = try XCTUnwrap(accepted.first)
      XCTAssertEqual(request.id, request.target.id)
      XCTAssertTrue(request.target.item == h.data.item)
      XCTAssertTrue(request.isCurrent(in: h.store, scene: scene))
      XCTAssertFalse(request.isCurrent(in: h.store, scene: nil))
      XCTAssertNotEqual(h.store.contextGeneration, context.generation)
    }

    func testPrepareRecentOpenRefusesOwnerSceneChangeDuringHydration() async throws {
      let h = try LocalPreviewHarness(test: self)
      try h.begin()
      h.driver.appeared()
      try await h.load()
      let locator = try XCTUnwrap(h.store.recents.entries.first)
      let scene = h.store.appLock.registerScene(
        state: .active, at: ProcessInfo.processInfo.systemUptime)
      let context = try XCTUnwrap(h.store.recentContext())
      let location = recentLocation(h)
      let gate = FavoritesGate<SearchLocation>()
      defer { Task { await gate.release(location) } }
      h.store.recents.installTestServices(
        RecentsServices(
          disk: h.disk, authorization: { .bearer("fixture-only") },
          resolve: { _, _ in await gate.value() }))

      var accepted: RecentFileOpenRequest?
      let opening = Task {
        await h.store.prepareRecentOpen(locator, context: context, scene: scene) {
          accepted = $0
        }
      }
      try await gate.entered()
      h.store.appLock.sceneChanged(
        scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime + 1)
      await gate.release(location)
      await opening.value

      XCTAssertNil(accepted)
      XCTAssertEqual(h.store.contextGeneration, context.generation)
    }

    private func recentLocation(_ h: LocalPreviewHarness) -> SearchLocation {
      SearchLocation.fixtureAtSpaceRoot(
        accountID: h.data.accountID, space: h.data.space,
        items: [h.data.item], selected: h.data.item)
    }
  }
#endif
