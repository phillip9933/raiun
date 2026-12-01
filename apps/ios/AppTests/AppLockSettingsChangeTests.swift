#if DEBUG
  import Combine
  import Darwin
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AppLockSettingsChangeTests: XCTestCase {
    private var lifecycleStep: TimeInterval = 0
    func testEnableDisableAndBothDelayDirectionsRequireFreshAuthorizationAndRevokeOldPermits()
      async throws
    {
      let off = AppLockPreferences()
      let short = AppLockPreferences(enabled: true, backgroundDelay: .oneMinute)
      let long = AppLockPreferences(enabled: true, backgroundDelay: .thirtyMinutes)
      let immediate = AppLockPreferences(enabled: true)
      let disabled = AppLockPreferences(enabled: false, backgroundDelay: .oneMinute)
      for (prior, proposed) in [(off, short), (short, disabled), (short, long), (long, immediate)] {
        let h = try AppLockHostedHarness(
          self, enabled: prior.enabled, delay: prior.backgroundDelay,
          accounts: [UITestFiles.account])
        try await ready(h)
        let admission = try h.access.captureAdmission()
        let contexts = h.authentication.contexts.count
        XCTAssertNil(h.access.requestSettingsChange(to: prior, from: h.scene))
        _ = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
        XCTAssertEqual(h.authentication.contexts.count, contexts + 1)
        XCTAssertNil(h.access.requestSettingsChange(to: proposed, from: h.scene))
        XCTAssertEqual(try h.settings.read(), prior)
        XCTAssertEqual(h.access.confirmedSettings, prior)
        try h.succeed()
        XCTAssertFalse(h.access.contentIsReady)
        XCTAssertFalse(h.access.accepts(admission))
        XCTAssertTrue(h.store.accounts.isEmpty)
        // No actor turn has allowed the asynchronous commit to write yet.
        XCTAssertEqual(try h.settings.read(), prior)
        await h.access.waitForReadmission()
        XCTAssertEqual(try h.settings.read(), proposed)
        XCTAssertEqual(h.access.confirmedSettings, proposed)
        XCTAssertFalse(h.access.settingsAreUnresolved)
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertFalse(h.access.accepts(admission))
        XCTAssertEqual(h.authentication.contexts.count, contexts + 1)

        let reopened = AppLockController(
          testSettings: h.settings,
          authentication: DeviceAuthentication(testDriver: { h.authentication.next() }))
        _ = reopened.registerScene(state: .active, at: ProcessInfo.processInfo.systemUptime)
        let root = h.root.appendingPathComponent("reopened-files")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = AppStore(
          testLibrary: FileLibrary(access: reopened, storageRoot: root), testAccounts: { [] })
        await store.restore()
        XCTAssertEqual(reopened.contentIsReady, !proposed.enabled)
        XCTAssertEqual(h.authentication.contexts.count, contexts + 1)
      }
    }

    func testPresealCancellationAndNativeFailuresPreserveOnlyThePriorSession() async throws {
      for error in [DeviceAuthenticationError.cancelled, .failed, .setupRequired, .unavailable] {
        let h = try AppLockHostedHarness(self)
        try await ready(h)
        let old = try h.access.captureAdmission()
        let proposed = AppLockPreferences(enabled: true)
        let id = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
        let oldReply = try XCTUnwrap(h.authentication.contexts.last?.reply)
        h.access.cancelSettingsChange(id, from: h.scene)
        oldReply(.success(()))
        XCTAssertTrue(h.access.accepts(old))
        XCTAssertEqual(try h.settings.read(), AppLockPreferences())
        XCTAssertFalse(h.access.settingsAreUnresolved)
        _ = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
        h.access.cancelSettingsChange(id, from: h.scene)
        let reply = try XCTUnwrap(h.authentication.contexts.last?.reply)
        reply(.failure(error))
        XCTAssertEqual(h.access.authenticationError, error)
        XCTAssertTrue(h.access.accepts(old))
        XCTAssertFalse(h.access.settingsChangeInProgress)
        XCTAssertFalse(h.access.settingsAreUnresolved)
        XCTAssertEqual(try h.settings.read(), AppLockPreferences())
        XCTAssertEqual(h.authentication.contexts.count, 2)
      }
    }

    func testSettingsResultWaitsForItsOwnOriginAndBackgroundDiscardsIt() async throws {
      for background in [false, true] {
        let h = try AppLockHostedHarness(self)
        try await ready(h)
        let time = ProcessInfo.processInfo.systemUptime + 10
        let other = h.access.registerScene(state: .active, at: time)
        let proposed = AppLockPreferences(enabled: true)
        _ = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
        h.access.sceneChanged(other, to: .inactive, at: time + 1)
        h.access.sceneChanged(other, to: .active, at: time + 2)
        h.access.sceneChanged(h.scene, to: .inactive, at: time + 3)
        try h.succeed()
        XCTAssertEqual(try h.settings.read(), AppLockPreferences())
        XCTAssertNil(h.access.requestSettingsChange(to: proposed, from: other))
        if background {
          h.access.sceneChanged(h.scene, to: .background, at: time + 4)
          try h.succeed()
        }
        h.access.sceneChanged(h.scene, to: .active, at: time + 5)
        await h.access.waitForReadmission()
        XCTAssertEqual(try h.settings.read(), background ? AppLockPreferences() : proposed)
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertEqual(h.authentication.contexts.count, 1)
      }
    }

    func testProtectedDataLossOriginRemovalAndLockDiscardOldSettingsSuccess() async throws {
      for cause in ["protected-data", "origin-removed", "explicit-lock"] {
        let h = try AppLockHostedHarness(self)
        try await ready(h)
        _ = try XCTUnwrap(
          h.access.requestSettingsChange(
            to: AppLockPreferences(enabled: true), from: h.scene))
        let reply = try XCTUnwrap(h.authentication.contexts.last?.reply)
        switch cause {
        case "protected-data": h.access.protectedDataChanged(false)
        case "origin-removed":
          h.access.unregisterScene(h.scene, at: ProcessInfo.processInfo.systemUptime + 10)
        default: h.access.lock()
        }
        reply(.success(()))
        await h.access.waitForReadmission()
        XCTAssertEqual(try h.settings.read(), AppLockPreferences())
        XCTAssertFalse(h.access.settingsAreUnresolved)
        XCTAssertFalse(h.access.settingsChangeInProgress)
        XCTAssertEqual(h.authentication.contexts.count, 1)
      }
    }

    func testNativeInvalidationReentryCannotCommitAnObsoleteSettingsPurpose() async throws {
      let h = try AppLockHostedHarness(self)
      try await ready(h)
      _ = try XCTUnwrap(
        h.access.requestSettingsChange(
          to: AppLockPreferences(enabled: true), from: h.scene))
      let context = try XCTUnwrap(h.authentication.contexts.last)
      defer { context.onInvalidate = nil }
      context.onInvalidate = { h.access.lock() }
      try h.succeed()
      await h.access.waitForReadmission()
      XCTAssertEqual(context.invalidations, 1)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertFalse(h.access.settingsAreUnresolved)
      XCTAssertFalse(h.access.settingsChangeInProgress)
      XCTAssertEqual(try h.settings.read(), AppLockPreferences())
    }

    func testPostSealAbortOfOffProposalCannotReopenViaRetryUnlockOrLifecycle() async throws {
      for cancel in [false, true] {
        let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
        try await ready(h)
        let held = AppLockHeldOperation(expectation(description: "Owned work holds settings drain"))
        defer { held.release() }
        _ = try XCTUnwrap(
          h.library.enqueueAccountTask(accountID: UITestFiles.account.id) {
            await held.wait()
          })
        let entered = await XCTWaiter().fulfillment(of: [held.entered], timeout: 3)
        XCTAssertEqual(entered, .completed)
        let id = try XCTUnwrap(
          h.access.requestSettingsChange(
            to: AppLockPreferences(enabled: true), from: h.scene))
        try h.succeed()
        if cancel {
          h.access.cancelSettingsChange(id, from: h.scene)
        } else {
          h.access.sceneChanged(
            h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime + 10)
        }
        held.release()
        await h.access.waitForReadmission()
        XCTAssertEqual(try h.settings.read(), AppLockPreferences())
        try await assertUnresolvedBarrier(h)
        let reconciliation = try XCTUnwrap(h.access.requestSettingsReconciliation(from: h.scene))
        h.access.cancelSettingsChange(reconciliation, from: h.scene)
        try await assertUnresolvedBarrier(h)
        _ = try XCTUnwrap(h.access.requestSettingsReconciliation(from: h.scene))
        try h.succeed()
        await h.access.waitForReadmission()
        XCTAssertTrue(h.access.contentIsReady)
        XCTAssertEqual(h.access.confirmedSettings, AppLockPreferences())
      }
    }

    func testWriteAndReadmissionWaitForActualOwnedTaskReturn() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      try await ready(h)
      let held = AppLockHeldOperation(expectation(description: "Owned work entered"))
      defer { held.release() }
      _ = try XCTUnwrap(
        h.library.enqueueAccountTask(accountID: UITestFiles.account.id) {
          await held.wait()
        })
      let entered = await XCTWaiter().fulfillment(of: [held.entered], timeout: 3)
      XCTAssertEqual(entered, .completed)
      let draining = expectation(description: "Settings task reached its drain")
      var signalled = false
      let observer = h.access.objectWillChange.sink {
        if h.access.phase == .draining && h.access.settingsChangeInProgress && !signalled {
          signalled = true
          draining.fulfill()
        }
      }
      let proposed = AppLockPreferences(enabled: true)
      _ = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
      try h.succeed()
      let began = await XCTWaiter().fulfillment(of: [draining], timeout: 3)
      XCTAssertEqual(began, .completed)
      XCTAssertEqual(try h.settings.read(), AppLockPreferences())
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertTrue(h.store.accounts.isEmpty)
      held.release()
      await h.access.waitForReadmission()
      XCTAssertEqual(try h.settings.read(), proposed)
      XCTAssertTrue(h.access.contentIsReady)
      withExtendedLifetime(observer) {}
    }

    func testRealAtomicReplacementDenialRemainsUnresolvedUntilReadOnlyReconciliation()
      async throws
    {
      let h = try AppLockHostedHarness(self)
      try await ready(h)
      let file = settingsFile(h)
      let bytes = try Data(contentsOf: file)
      var information = stat()
      XCTAssertEqual(Darwin.lstat(file.path, &information), 0)
      let original = information.st_flags
      guard Darwin.chflags(file.path, original | UInt32(UF_IMMUTABLE)) == 0 else {
        XCTFail("The private settings fixture could not establish real replacement denial.")
        return
      }
      defer { _ = Darwin.chflags(file.path, original) }
      _ = try XCTUnwrap(
        h.access.requestSettingsChange(
          to: AppLockPreferences(enabled: true), from: h.scene))
      try h.succeed()
      await h.access.waitForReadmission()
      XCTAssertEqual(h.access.settingsChangeError, .uncertainWrite)
      XCTAssertEqual(h.access.settingsReadback, .prior)
      XCTAssertEqual(try Data(contentsOf: file), bytes)
      try await assertUnresolvedBarrier(h)
      _ = try XCTUnwrap(h.access.requestSettingsReconciliation(from: h.scene))
      try h.succeed()
      await h.access.waitForReadmission()
      // Immutable remains set: reconciliation must not attempt another write.
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(try Data(contentsOf: file), bytes)
      XCTAssertEqual(h.access.lastSettingsWriteError, .uncertainWrite)
    }

    func testReplacementBeforeReportedFailureCannotBypassFreshReconciliation() async throws {
      let h = try AppLockHostedHarness(self, reportFailureAfterWrite: true)
      try await ready(h)
      let proposed = AppLockPreferences(enabled: true, backgroundDelay: .fiveMinutes)
      _ = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
      let oldReply = try XCTUnwrap(h.authentication.contexts.last?.reply)
      try h.succeed()
      await h.access.waitForReadmission()
      XCTAssertEqual(try h.settings.read(), proposed)
      XCTAssertEqual(h.access.settingsReadback, .proposal)
      XCTAssertEqual(h.access.settingsChangeError, .uncertainWrite)
      try await assertUnresolvedBarrier(h)
      _ = try XCTUnwrap(h.access.requestSettingsReconciliation(from: h.scene))
      oldReply(.success(()))
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertTrue(h.access.settingsChangeInProgress)
      try h.succeed()
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.access.confirmedSettings, proposed)
      XCTAssertNil(h.access.settingsChangeError)
      XCTAssertEqual(h.access.lastSettingsWriteError, .uncertainWrite)
      XCTAssertEqual(h.authentication.contexts.count, 2)
    }

    func testMalformedOrUnrelatedCanonicalStateCannotBeOverwrittenOrReconciled() async throws {
      for malformed in [false, true] {
        let h = try AppLockHostedHarness(self)
        try await ready(h)
        if malformed {
          try Data("invalid private settings".utf8).write(
            to: settingsFile(h), options: [.atomic, .completeFileProtection])
          try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: settingsFile(h).path)
        } else {
          try h.settings.write(AppLockPreferences(enabled: true, backgroundDelay: .thirtyMinutes))
        }
        let bytes = try Data(contentsOf: settingsFile(h))
        XCTAssertNil(
          h.access.requestSettingsChange(
            to: AppLockPreferences(enabled: true), from: h.scene))
        XCTAssertTrue(h.authentication.contexts.isEmpty)
        try await assertUnresolvedBarrier(h)
        _ = try XCTUnwrap(h.access.requestSettingsReconciliation(from: h.scene))
        try h.succeed()
        await h.access.waitForReadmission()
        XCTAssertTrue(h.access.settingsAreUnresolved)
        XCTAssertEqual(h.access.phase, .blocked)
        XCTAssertEqual(try Data(contentsOf: settingsFile(h)), bytes)
        XCTAssertFalse(h.access.contentIsReady)
      }
    }

    func testChangedPriorDuringRetirementIsNeverOverwritten() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      try await ready(h)
      let held = AppLockHeldOperation(
        expectation(description: "Settings waits for real task return"))
      defer { held.release() }
      _ = try XCTUnwrap(
        h.library.enqueueAccountTask(accountID: UITestFiles.account.id) {
          await held.wait()
        })
      let entered = await XCTWaiter().fulfillment(of: [held.entered], timeout: 3)
      XCTAssertEqual(entered, .completed)
      _ = try XCTUnwrap(
        h.access.requestSettingsChange(
          to: AppLockPreferences(enabled: true), from: h.scene))
      try h.succeed()
      let other = AppLockPreferences(enabled: true, backgroundDelay: .thirtyMinutes)
      try h.settings.write(other)
      held.release()
      await h.access.waitForReadmission()
      XCTAssertEqual(try h.settings.read(), other)
      XCTAssertEqual(h.access.settingsChangeError, .changed)
      XCTAssertEqual(h.access.settingsReadback, .other)
      try await assertUnresolvedBarrier(h)
    }

    func testSynchronousObserversCannotStartOrCommitSupersededSettingsIntent() async throws {
      for beforeNative in [false, true] {
        let h = try AppLockHostedHarness(self)
        try await ready(h)
        var intercepted = false
        let observer = h.access.objectWillChange.sink {
          guard !intercepted, h.access.settingsChangeInProgress,
            beforeNative || h.access.phase == .draining
          else { return }
          intercepted = true
          h.access.lock()
        }
        _ = h.access.requestSettingsChange(to: AppLockPreferences(enabled: true), from: h.scene)
        if !beforeNative { try h.succeed() }
        await h.access.waitForReadmission()
        XCTAssertTrue(intercepted)
        XCTAssertEqual(h.authentication.contexts.count, beforeNative ? 0 : 1)
        XCTAssertFalse(h.access.settingsChangeInProgress)
        XCTAssertEqual(h.access.settingsAreUnresolved, !beforeNative)
        XCTAssertFalse(h.access.contentIsReady)
        XCTAssertEqual(try h.settings.read(), AppLockPreferences())
        withExtendedLifetime(observer) {}
      }
    }

    func testSettingsOriginRemainsCurrentThroughActualPreparationAndOwnerPublication()
      async throws
    {
      for stage in SettingsPublicationStage.allCases {
        for removed in [false, true] {
          for enabled in [false, true] {
            let h = try AppLockHostedHarness(
              self, enabled: !enabled, delay: .oneMinute, accounts: [UITestFiles.account])
            try await ready(h)
            let old = try h.access.captureAdmission()
            let time = ProcessInfo.processInfo.systemUptime + 10
            let other = h.access.registerScene(state: .active, at: time)
            let contexts = h.authentication.contexts.count
            let proposed = AppLockPreferences(enabled: enabled, backgroundDelay: .oneMinute)
            var intercepted = false
            var provisional: AppLockController.Admission?
            let publisher =
              stage == .store
              ? h.store.objectWillChange
              : stage == .library ? h.library.objectWillChange : h.access.objectWillChange
            let observer = publisher.sink {
              let expected: AppLockController.Phase = stage == .preparing ? .preparing : .ready
              guard !intercepted, h.access.phase == expected,
                (try? h.settings.read()) == proposed
              else { return }
              intercepted = true
              if expected == .ready {
                provisional = try? h.access.captureAdmission()
                XCTAssertNotNil(provisional)
              }
              if removed {
                h.access.unregisterScene(h.scene, at: time + 1)
              } else {
                h.access.sceneChanged(h.scene, to: .inactive, at: time + 1)
              }
              XCTAssertFalse(h.access.contentIsReady)
              if let provisional { XCTAssertFalse(h.access.accepts(provisional)) }
            }
            _ = try XCTUnwrap(h.access.requestSettingsChange(to: proposed, from: h.scene))
            try h.succeed()
            await h.access.waitForReadmission()
            XCTAssertTrue(intercepted)
            XCTAssertEqual(try h.settings.read(), proposed)
            XCTAssertTrue(h.access.settingsAreUnresolved)
            XCTAssertEqual(h.access.phase, .blocked)
            XCTAssertTrue(h.store.accounts.isEmpty)
            XCTAssertNil(h.store.selectedAccount)
            XCTAssertTrue(h.store.items.isEmpty)
            XCTAssertTrue(h.library.transfers.isEmpty)
            XCTAssertTrue(h.library.offline.isEmpty)
            XCTAssertFalse(h.access.accepts(old))
            if let provisional { XCTAssertFalse(h.access.accepts(provisional)) }
            try await assertUnresolvedBarrier(h)
            _ = try XCTUnwrap(h.access.requestSettingsReconciliation(from: other))
            try h.succeed()
            await h.access.waitForReadmission()
            XCTAssertEqual(h.authentication.contexts.count, contexts + 2)
            XCTAssertEqual(try h.settings.read(), proposed)
            XCTAssertEqual(h.access.confirmedSettings, proposed)
            XCTAssertTrue(h.access.contentIsReady)
            XCTAssertEqual(h.store.accounts, [UITestFiles.account])
            XCTAssertFalse(h.access.accepts(old))
            if let provisional { XCTAssertFalse(h.access.accepts(provisional)) }
            // Successful owner publication discharges settings-specific origin authority.
            _ = h.access.registerScene(state: .active, at: time + 1000)
            h.access.unregisterScene(other, at: time + 1001)
            XCTAssertTrue(h.access.contentIsReady)
            withExtendedLifetime(observer) {}
          }
        }
      }
    }

    func testDisableCannotChangeRetainedDelayAndRefusalDoesNotPromptOrWrite() async throws {
      for enabled in [false, true] {
        let h = try AppLockHostedHarness(self, enabled: enabled, delay: .thirtyMinutes)
        try await ready(h)
        let prior = try h.settings.read()
        let bytes = try Data(contentsOf: settingsFile(h))
        let contexts = h.authentication.contexts.count
        let admission = try h.access.captureAdmission()
        XCTAssertNil(h.access.requestSettingsChange(to: AppLockPreferences(), from: h.scene))
        XCTAssertEqual(h.authentication.contexts.count, contexts)
        XCTAssertEqual(try Data(contentsOf: settingsFile(h)), bytes)
        XCTAssertEqual(h.access.confirmedSettings, prior)
        XCTAssertTrue(h.access.accepts(admission))
        XCTAssertFalse(h.access.settingsChangeInProgress)
        XCTAssertFalse(h.access.settingsAreUnresolved)
      }
    }

    private enum SettingsPublicationStage: CaseIterable { case preparing, ready, store, library }

    private func ready(_ h: AppLockHostedHarness) async throws {
      await h.store.restore()
      if !h.access.contentIsReady {
        h.access.requestUnlock(from: h.scene)
        try h.succeed()
        await h.access.waitForReadmission()
      }
      XCTAssertTrue(h.access.contentIsReady)
    }

    private func settingsFile(_ h: AppLockHostedHarness) -> URL {
      h.root.appendingPathComponent("settings/AppLock/settings.json")
    }

    private func assertUnresolvedBarrier(_ h: AppLockHostedHarness) async throws {
      let contexts = h.authentication.contexts.count
      await h.access.retryPreparation()
      h.access.requestUnlock(from: h.scene)
      h.access.lock()
      lifecycleStep += 10
      let time = ProcessInfo.processInfo.systemUptime + 100 + lifecycleStep
      h.access.sceneChanged(h.scene, to: .background, at: time)
      h.access.sceneChanged(h.scene, to: .active, at: time + 1)
      h.access.protectedDataChanged(false)
      h.access.protectedDataChanged(true)
      await h.access.waitForReadmission()
      XCTAssertEqual(h.authentication.contexts.count, contexts)
      XCTAssertTrue(h.access.settingsAreUnresolved)
      XCTAssertEqual(h.access.phase, .blocked)
      XCTAssertNil(h.access.confirmedSettings)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertTrue(h.store.accounts.isEmpty)
      XCTAssertThrowsError(try h.access.captureAdmission())
      XCTAssertNil(
        h.access.requestSettingsChange(
          to: AppLockPreferences(enabled: true), from: h.scene))
    }
  }
#endif
