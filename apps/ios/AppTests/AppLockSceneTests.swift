#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  private final class AppLockSceneObservation {
    var intercepted = false
    var provisional: AppLockController.Admission?
  }

  @MainActor
  final class AppLockSceneTests: XCTestCase {
    func testRegistryAggregatesWithoutReusingRemovedIdentityOrChangingDuplicates() {
      var scenes = AppLockSceneState()
      XCTAssertEqual(scenes.aggregate, .background)
      let first = scenes.register(.active)
      let second = scenes.register(.inactive)
      XCTAssertEqual(scenes.aggregate, .active)
      let revision = scenes.revision
      XCTAssertFalse(scenes.update(first, to: .active))
      XCTAssertEqual(scenes.revision, revision)
      XCTAssertTrue(scenes.remove(first))
      XCTAssertEqual(scenes.aggregate, .inactive)
      XCTAssertNil(scenes.state(of: first))
      XCTAssertFalse(scenes.update(first, to: .active))
      let replacement = scenes.register(.background)
      XCTAssertNotEqual(first, replacement)
      XCTAssertTrue(scenes.remove(second))
      XCTAssertEqual(scenes.aggregate, .background)
      let removedRevision = scenes.revision
      XCTAssertFalse(scenes.remove(second))
      XCTAssertEqual(scenes.revision, removedRevision)
    }

    func testPickerSceneReviewExpiresAfterInactiveRoundTripInMultiwindowMode() throws {
      let h = try AppLockHostedHarness(self)
      let time = ProcessInfo.processInfo.systemUptime
      let origin = h.access.registerScene(state: .active, at: time)
      let another = h.access.registerScene(state: .active, at: time)
      let revision = try XCTUnwrap(h.access.activeSceneRevision(origin))

      h.access.sceneChanged(origin, to: .inactive, at: time + 1)
      XCTAssertNil(h.access.activeSceneRevision(origin))
      XCTAssertTrue(h.access.sceneIsActive(another))
      h.access.sceneChanged(origin, to: .active, at: time + 2)
      XCTAssertNotEqual(try XCTUnwrap(h.access.activeSceneRevision(origin)), revision)
    }

    func testOwnerSceneRevisionIgnoresOtherWindowsAndExpiresOnOwnerInactivity() throws {
      let h = try AppLockHostedHarness(self)
      let time = ProcessInfo.processInfo.systemUptime
      let owner = h.access.registerScene(state: .active, at: time)
      let revision = try XCTUnwrap(h.access.ownerSceneRevision(owner))
      let other = h.access.registerScene(state: .active, at: time + 1)
      h.access.sceneChanged(other, to: .inactive, at: time + 2)
      XCTAssertEqual(h.access.ownerSceneRevision(owner), revision)
      h.access.sceneChanged(other, to: .active, at: time + 3)
      h.access.sceneChanged(owner, to: .inactive, at: time + 4)
      XCTAssertTrue(h.access.sceneIsActive(other))
      XCTAssertNil(h.access.ownerSceneRevision(owner))
      h.access.sceneChanged(owner, to: .active, at: time + 5)
      XCTAssertNotEqual(try XCTUnwrap(h.access.ownerSceneRevision(owner)), revision)
    }

    func testQueuedActivationCannotPrepareAfterNewerBackground() async throws {
      let h = try AppLockHostedHarness(self, enabled: true, delay: .oneMinute)
      await h.store.restore()
      h.access.requestUnlock(from: h.scene)
      try h.succeed()
      await h.access.waitForReadmission()
      let old = try h.access.captureAdmission()
      let time = ProcessInfo.processInfo.systemUptime + 10
      h.access.sceneChanged(h.scene, to: .background, at: time)
      h.access.sceneChanged(h.scene, to: .active, at: time + 1)
      // No actor turn occurs before this newer denial supersedes the queued preparation.
      h.access.sceneChanged(h.scene, to: .background, at: time + 2)
      await h.access.waitForReadmission()
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertFalse(h.access.accepts(old))
      await h.activate(at: time + 3)
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertEqual(h.authentication.contexts.count, 1)
      XCTAssertFalse(h.access.accepts(old))
    }

    func testDisabledProtectedDataReturnPreparesFreshContentWithoutAuthentication() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      await h.store.restore()
      let old = try h.access.captureAdmission()
      h.access.protectedDataChanged(false)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertTrue(h.store.accounts.isEmpty)
      h.access.protectedDataChanged(true)
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertEqual(h.store.accounts, [UITestFiles.account])
      XCTAssertFalse(h.access.accepts(old))
      XCTAssertNoThrow(try h.access.captureAdmission())
      XCTAssertTrue(h.authentication.contexts.isEmpty)
    }

    func testColdUnavailableDisabledBootstrapWaitsForDataAndPreservesObserverSeal() async throws {
      let h = try AppLockHostedHarness(
        self, accounts: [UITestFiles.account], protectedDataAvailable: false)
      let state = AppLockSceneObservation()
      let observer = h.access.objectWillChange.sink {
        guard h.access.phase == .locked, !state.intercepted else { return }
        state.intercepted = true
        h.access.lock()
      }
      await h.store.restore()
      await h.access.waitForReadmission()
      XCTAssertTrue(state.intercepted)
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertEqual(h.content.reads, 0)
      XCTAssertTrue(h.store.accounts.isEmpty)
      XCTAssertThrowsError(try h.access.captureAdmission())
      XCTAssertTrue(h.authentication.contexts.isEmpty)
      h.access.protectedDataChanged(true)
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertEqual(h.store.accounts, [UITestFiles.account])
      XCTAssertNoThrow(try h.access.captureAdmission())
      XCTAssertTrue(h.authentication.contexts.isEmpty)
      withExtendedLifetime(observer) {}
    }

    func testPrebootstrapLossOverridesInitialAvailabilityUntilExplicitReturn() async throws {
      let h = try AppLockHostedHarness(
        self, accounts: [UITestFiles.account], protectedDataAvailable: true)
      h.access.protectedDataChanged(false)
      XCTAssertEqual(h.access.phase, .bootstrapping)
      await h.store.restore()
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertEqual(h.content.reads, 0)
      XCTAssertTrue(h.store.accounts.isEmpty)
      XCTAssertThrowsError(try h.access.captureAdmission())
      XCTAssertTrue(h.authentication.contexts.isEmpty)
      h.access.protectedDataChanged(true)
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertEqual(h.store.accounts, [UITestFiles.account])
      XCTAssertTrue(h.authentication.contexts.isEmpty)
    }

    func testCancelledDisabledBootstrapBlocksUntilUncancelledExplicitRetry() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      let bootstrap = Task { @MainActor in await h.store.restore() }
      bootstrap.cancel()
      await bootstrap.value
      XCTAssertEqual(h.access.phase, .blocked)
      XCTAssertEqual(h.content.reads, 0)
      XCTAssertTrue(h.store.accounts.isEmpty)
      XCTAssertThrowsError(try h.access.captureAdmission())
      XCTAssertTrue(h.authentication.contexts.isEmpty)
      await h.access.retryPreparation()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertEqual(h.store.accounts, [UITestFiles.account])
      XCTAssertNoThrow(try h.access.captureAdmission())
      XCTAssertTrue(h.authentication.contexts.isEmpty)
    }

    func testFirstUnchangedAvailabilityPreservesEachPreparationPublication() async throws {
      for observedPhase in [AppLockController.Phase.draining, .preparing, .ready] {
        let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
        let state = AppLockSceneObservation()
        let observer = h.access.objectWillChange.sink {
          guard h.access.phase == observedPhase, !state.intercepted else { return }
          state.intercepted = true
          state.provisional = try? h.access.captureAdmission()
          h.access.protectedDataChanged(true)
        }
        await h.store.restore()
        await h.access.waitForReadmission()
        XCTAssertTrue(state.intercepted)
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertEqual(h.content.reads, 1)
        XCTAssertEqual(h.store.accounts, [UITestFiles.account])
        XCTAssertNoThrow(try h.access.captureAdmission())
        if observedPhase == .ready {
          XCTAssertTrue(h.access.accepts(try XCTUnwrap(state.provisional)))
        }
        XCTAssertTrue(h.authentication.contexts.isEmpty)
        withExtendedLifetime(observer) {}
      }
    }

    func testProtectedDataReturnDoesNotUnlockEnabledOrMalformedSettings() async throws {
      let enabled = try AppLockHostedHarness(self, enabled: true)
      await enabled.store.restore()
      enabled.access.requestUnlock(from: enabled.scene)
      try enabled.succeed()
      await enabled.access.waitForReadmission()
      enabled.access.protectedDataChanged(false)
      enabled.access.protectedDataChanged(true)
      await enabled.access.waitForReadmission()
      XCTAssertEqual(enabled.access.phase, .locked)
      XCTAssertEqual(enabled.content.reads, 1)
      XCTAssertEqual(enabled.authentication.contexts.count, 1)

      let malformed = try AppLockHostedHarness(self)
      await malformed.store.restore()
      malformed.access.protectedDataChanged(false)
      let file = malformed.root.appendingPathComponent("settings/AppLock/settings.json")
      try Data("{\"version\":99}".utf8).write(to: file, options: .completeFileProtection)
      malformed.access.protectedDataChanged(true)
      await malformed.access.waitForReadmission()
      XCTAssertEqual(malformed.access.phase, .blocked)
      XCTAssertEqual(malformed.content.reads, 1)
      XCTAssertFalse(malformed.access.contentIsReady)
      XCTAssertTrue(malformed.authentication.contexts.isEmpty)
    }

    func testInactiveOriginBuffersSuccessEvenWhenAnotherSceneIsActive() async throws {
      let h = try AppLockHostedHarness(self, enabled: true)
      await h.store.restore()
      let time = ProcessInfo.processInfo.systemUptime + 10
      let second = h.access.registerScene(state: .active, at: time)
      h.access.requestUnlock(from: h.scene)
      h.access.sceneChanged(h.scene, to: .inactive, at: time + 1)
      XCTAssertEqual(h.authentication.contexts.first?.invalidations, 0)
      try h.succeed()
      XCTAssertEqual(h.access.phase, .authenticating)
      XCTAssertEqual(h.content.reads, 0)
      h.access.sceneChanged(second, to: .inactive, at: time + 2)
      h.access.sceneChanged(second, to: .active, at: time + 3)
      await h.access.waitForReadmission()
      XCTAssertEqual(h.content.reads, 0)
      h.access.sceneChanged(h.scene, to: .active, at: time + 4)
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertEqual(h.authentication.contexts.count, 1)
    }

    func testOtherSceneInactivityDoesNotCancelActiveOrigin() async throws {
      let h = try AppLockHostedHarness(self, enabled: true)
      await h.store.restore()
      let time = ProcessInfo.processInfo.systemUptime + 10
      let second = h.access.registerScene(state: .active, at: time)
      h.access.requestUnlock(from: h.scene)
      h.access.sceneChanged(second, to: .inactive, at: time + 1)
      XCTAssertEqual(h.access.phase, .authenticating)
      XCTAssertEqual(h.authentication.contexts.first?.invalidations, 0)
      try h.succeed()
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertEqual(h.authentication.contexts.count, 1)
    }

    func testOriginBackgroundOrRemovalRejectsLateResultsAndStaleOrigin() async throws {
      for remove in [false, true] {
        let h = try AppLockHostedHarness(self, enabled: true)
        await h.store.restore()
        let time = ProcessInfo.processInfo.systemUptime + 10
        let second = h.access.registerScene(state: .active, at: time)
        h.access.requestUnlock(from: h.scene)
        let first = try XCTUnwrap(h.authentication.contexts.first)
        if remove {
          h.access.unregisterScene(h.scene, at: time + 1)
        } else {
          h.access.sceneChanged(h.scene, to: .background, at: time + 1)
        }
        XCTAssertEqual(first.invalidations, 1)
        XCTAssertEqual(h.access.phase, .locked)
        h.access.requestUnlock(from: h.scene)
        XCTAssertEqual(h.authentication.contexts.count, 1)
        h.access.requestUnlock(from: second)
        XCTAssertEqual(h.authentication.contexts.count, 2)
        try XCTUnwrap(first.reply)(.success(()))
        XCTAssertEqual(h.access.phase, .authenticating)
        XCTAssertEqual(h.content.reads, 0)
        try h.succeed()
        await h.access.waitForReadmission()
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertEqual(h.content.reads, 1)
      }
    }

    func testCancellationReentryCannotOverwriteNewerSeal() async throws {
      let h = try AppLockHostedHarness(self, enabled: true)
      await h.store.restore()
      let time = ProcessInfo.processInfo.systemUptime + 10
      let second = h.access.registerScene(state: .active, at: time)
      h.access.requestUnlock(from: h.scene)
      let native = try XCTUnwrap(h.authentication.contexts.first)
      native.onInvalidate = {
        h.access.lock()
        h.access.unregisterScene(second, at: time + 2)
      }
      h.access.sceneChanged(h.scene, to: .background, at: time + 1)
      try XCTUnwrap(native.reply)(.success(()))
      await h.access.waitForReadmission()
      XCTAssertEqual(native.invalidations, 1)
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 0)
      XCTAssertEqual(h.authentication.contexts.count, 1)
    }

    func testSameAggregateChangesPreservePreparationAndCommittedReadiness() async throws {
      for observedPhase in [AppLockController.Phase.draining, .ready] {
        let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
        let state = AppLockSceneObservation()
        let observer = h.access.objectWillChange.sink {
          guard h.access.phase == observedPhase, !state.intercepted else { return }
          state.intercepted = true
          state.provisional = try? h.access.captureAdmission()
          let second = h.access.registerScene(
            state: .active, at: ProcessInfo.processInfo.systemUptime)
          h.access.sceneChanged(second, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        }
        await h.store.restore()
        await h.access.waitForReadmission()
        XCTAssertTrue(state.intercepted)
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertEqual(h.content.reads, 1)
        XCTAssertEqual(h.store.accounts, [UITestFiles.account])
        if observedPhase == .ready {
          XCTAssertTrue(h.access.accepts(try XCTUnwrap(state.provisional)))
        }
        let ready = try h.access.captureAdmission()
        let third = h.access.registerScene(
          state: .background, at: ProcessInfo.processInfo.systemUptime)
        h.access.unregisterScene(third, at: ProcessInfo.processInfo.systemUptime)
        await h.access.waitForReadmission()
        XCTAssertEqual(h.content.reads, 1)
        XCTAssertTrue(h.access.accepts(ready))
        withExtendedLifetime(observer) {}
      }
    }

    func testRealEligibilityReentryRevokesProvisionalAdmissionThroughOwnerPublication() async throws
    {
      for publication in ["controller", "store", "library"] {
        let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
        let state = AppLockSceneObservation()
        let publisher =
          publication == "controller"
          ? h.access.objectWillChange
          : publication == "store" ? h.store.objectWillChange : h.library.objectWillChange
        let observer = publisher.sink {
          guard h.access.phase == .ready, !state.intercepted else { return }
          state.intercepted = true
          state.provisional = try? h.access.captureAdmission()
          let time = ProcessInfo.processInfo.systemUptime
          h.access.sceneChanged(h.scene, to: .inactive, at: time)
          h.access.sceneChanged(h.scene, to: .active, at: time)
        }
        await h.store.restore()
        await h.access.waitForReadmission()
        XCTAssertTrue(state.intercepted)
        XCTAssertFalse(h.access.accepts(try XCTUnwrap(state.provisional)))
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertNoThrow(try h.access.captureAdmission())
        XCTAssertEqual(h.store.accounts, [UITestFiles.account])
        XCTAssertEqual(h.content.reads, 2)
        XCTAssertTrue(h.authentication.contexts.isEmpty)
        withExtendedLifetime(observer) {}
      }
    }

    func testDuplicateBackgroundCannotExtendGraceOrStartAnotherReadmission() async throws {
      let h = try AppLockHostedHarness(self, enabled: true, delay: .oneMinute)
      await h.store.restore()
      h.access.requestUnlock(from: h.scene)
      try h.succeed()
      await h.access.waitForReadmission()
      let time = ProcessInfo.processInfo.systemUptime + 10
      h.access.sceneChanged(h.scene, to: .background, at: time)
      h.access.sceneChanged(h.scene, to: .background, at: time + 59)
      await h.activate(at: time + 60)
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertEqual(h.authentication.contexts.count, 1)
    }

    func testLatestPreparationSurvivesEligibilityChangeDuringRetiringDrain() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      await h.store.restore()
      let old = try h.access.captureAdmission()
      let entered = expectation(description: "Retiring library operation started")
      let held = AppLockHeldOperation(entered)
      let id = try XCTUnwrap(
        h.library.enqueueAccountTask(accountID: UITestFiles.account.id) { await held.wait() })
      let started = await XCTWaiter().fulfillment(of: [entered], timeout: 3)
      XCTAssertEqual(started, .completed)
      h.access.lock()
      let state = AppLockSceneObservation()
      let draining = expectation(description: "First preparation was superseded during drain")
      let observer = h.access.objectWillChange.sink {
        guard h.access.phase == .draining, !state.intercepted else { return }
        state.intercepted = true
        let time = ProcessInfo.processInfo.systemUptime
        h.access.sceneChanged(h.scene, to: .inactive, at: time)
        h.access.sceneChanged(h.scene, to: .active, at: time)
        draining.fulfill()
      }
      let time = ProcessInfo.processInfo.systemUptime
      h.access.sceneChanged(h.scene, to: .inactive, at: time)
      h.access.sceneChanged(h.scene, to: .active, at: time)
      let superseded = await XCTWaiter().fulfillment(of: [draining], timeout: 3)
      XCTAssertEqual(superseded, .completed)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertFalse(h.access.contentIsReady)
      held.release()
      await h.access.waitForReadmission()
      await h.library.waitForAccountTask(id)
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertFalse(h.access.accepts(old))
      withExtendedLifetime(observer) {}
    }

    func testInactiveOriginBeforeEvaluationDoesNotOrphanPromptWithAnotherActiveScene() async throws
    {
      let h = try AppLockHostedHarness(self, enabled: true)
      await h.store.restore()
      _ = h.access.registerScene(state: .active, at: ProcessInfo.processInfo.systemUptime)
      let state = AppLockSceneObservation()
      let observer = h.access.objectWillChange.sink {
        guard h.access.phase == .authenticating, !state.intercepted else { return }
        state.intercepted = true
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
      }
      h.access.requestUnlock(from: h.scene)
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertTrue(h.authentication.contexts.isEmpty)
      h.access.sceneChanged(h.scene, to: .active, at: ProcessInfo.processInfo.systemUptime)
      XCTAssertTrue(h.authentication.contexts.isEmpty)
      h.access.requestUnlock(from: h.scene)
      XCTAssertEqual(h.authentication.contexts.count, 1)
      h.access.lock()
      withExtendedLifetime(observer) {}
    }
  }
#endif
