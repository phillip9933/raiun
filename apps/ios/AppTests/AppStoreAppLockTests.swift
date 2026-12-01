#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AppStoreAppLockTests: XCTestCase {
    func testSharedRestorationStartsOnceAndCallerCancellationDoesNotCancelBootstrap() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      let request = Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        return h.store.startRestorationIfNeeded()
      }
      let owned = await request.value
      await owned.value
      await h.store.startRestorationIfNeeded().value
      XCTAssertTrue(h.store.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      h.access.lock()
      await h.store.startRestorationIfNeeded().value
      XCTAssertFalse(h.store.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
    }

    func testProductionStoreStartsSealedAndDirectEffectsRefuseBeforeCredentialsOrNetwork()
      async throws
    {
      let store = AppStore()
      XCTAssertFalse(store.contentIsReady)
      XCTAssertNil(store.searchContext())
      XCTAssertNil(store.recentContext())
      let connected = await store.connect(
        server: "https://example.invalid", username: "test", password: "test")
      XCTAssertFalse(connected)
      XCTAssertThrowsError(try store.appLock.captureAdmission())
      do {
        _ = try await store.network {
          XCTFail("Sealed network must not start")
          return 1
        }
        XCTFail("Expected refusal")
      } catch {}
      XCTAssertTrue(store.accounts.isEmpty)
    }

    func testPreviouslyCancelledRequestStillJoinsBeforeReadmissionAndCannotPublish() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      await h.store.restore()
      let started = expectation(description: "Registered request started")
      let held = AppLockHeldOperation(started)
      var published = false
      let operation = Task { @MainActor in
        do {
          _ = try await h.store.network {
            await held.wait()
            return 7
          }
          published = true
        } catch {}
      }
      let began = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(began, .completed)
      // This cancels the request through the earlier navigation path, not the lock path.
      await h.store.selectAccount(UITestFiles.account)
      h.access.lock()
      let waiting = expectation(description: "Readmission started joining the cancelled request")
      var signalled = false
      let observer = h.access.objectWillChange.sink {
        if h.access.phase == .draining && !signalled {
          signalled = true
          waiting.fulfill()
        }
      }
      let readmission = Task {
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        await h.activate(at: ProcessInfo.processInfo.systemUptime + 10)
      }
      let draining = await XCTWaiter().fulfillment(of: [waiting], timeout: 3)
      XCTAssertEqual(draining, .completed)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertFalse(h.access.contentIsReady)
      held.release()
      await operation.value
      await readmission.value
      XCTAssertFalse(published)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertTrue(h.access.contentIsReady)
      withExtendedLifetime(observer) {}
    }

    func testOldPickerDestinationAndContextStayInvalidAfterSameAccountReadmission() async throws {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space,
        items: UITestFiles.items, sampleMode: false)
      let context = try XCTUnwrap(store.searchContext())
      let destination = UploadDestination(
        account: UITestFiles.account, space: UITestFiles.space, folder: UITestFiles.root,
        generation: store.contextGeneration)
      store.appLock.lock()
      let preparation = try store.appLock.beginHostedPreparation()
      _ = try store.appLock.commitHostedPreparation(preparation)
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space,
        items: UITestFiles.items, sampleMode: false)
      XCTAssertFalse(store.searchContextIsCurrent(context))
      XCTAssertNotEqual(store.contextGeneration, destination.generation)
      var released = false
      XCTAssertThrowsError(
        try store.upload(
          source: URL(fileURLWithPath: "/unowned-test-source"), name: "sample.txt",
          destination: destination, sourceFinished: { released = true }))
      XCTAssertFalse(released)
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    func testRemovalReceiptsRequireSuccessfulDeletionAndFullJournalCommit() throws {
      enum Failure: Error { case controlled }
      let pending = Data(
        "{\"version\":1,\"accounts\":[],\"pendingRemovalIDs\":[\"removed\"]}".utf8)
      for failure in ["none", "delete", "save"] {
        var bytes = pending
        var deleted: [String] = []
        var returned: AccountReadReceipt?
        do {
          returned = try AccountStorage.testReadWithRemovalReceipt(
            load: { bytes },
            save: {
              if failure == "save" { throw Failure.controlled }
              bytes = $0
            },
            delete: {
              if failure == "delete" { throw Failure.controlled }
              deleted.append($0)
            })
        } catch {
          XCTAssertNotEqual(failure, "none")
        }
        if failure == "none" {
          XCTAssertEqual(returned?.completedRemovalIDs, ["removed"])
          XCTAssertEqual(deleted, ["removed"])
          XCTAssertNotEqual(bytes, pending)
        } else {
          XCTAssertNil(returned)
          XCTAssertEqual(bytes, pending)
        }
      }
      let absent = try AccountStorage.testReadWithRemovalReceipt(
        load: { nil }, save: { _ in XCTFail("Absence must not write") },
        delete: { _ in XCTFail("Absence is not removal proof") })
      XCTAssertTrue(absent.accounts.isEmpty)
      XCTAssertTrue(absent.completedRemovalIDs.isEmpty)
    }

    func testSynchronousPublicationObserverCannotRepopulateClosedOrLaterContent() async throws {
      for libraryObserver in [false, true] {
        let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
        var sealed = false
        let publisher = libraryObserver ? h.library.objectWillChange : h.store.objectWillChange
        let observer = publisher.sink {
          if h.access.phase == .ready && !sealed {
            sealed = true
            h.access.lock()
          }
        }
        await h.store.restore()
        XCTAssertTrue(sealed)
        XCTAssertFalse(h.store.contentIsReady)
        XCTAssertTrue(h.store.accounts.isEmpty)
        XCTAssertNil(h.store.selectedAccount)
        XCTAssertTrue(h.store.items.isEmpty)
        XCTAssertThrowsError(try h.access.captureAdmission())
        let changed = SavedAccount(
          id: UITestFiles.account.id, server: UITestFiles.server, username: "fixture",
          displayName: "Freshly restored account")
        h.content.accounts = [changed]
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        await h.activate(at: ProcessInfo.processInfo.systemUptime + 10)
        XCTAssertTrue(h.store.contentIsReady)
        XCTAssertEqual(h.store.accounts, [changed])
        XCTAssertNil(h.store.selectedAccount)
        withExtendedLifetime(observer) {}
      }
    }
  }
#endif
