#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class AppLockUITestFixtureTests: XCTestCase {
    private func make(_ mode: AppLockUITestFixture.Mode, observesCover: Bool = false) throws
      -> (store: AppStore, fixture: AppLockUITestFixture, scene: AppLockSceneState.ID)
    {
      var arguments = ["--ui-testing", "--ui-app-lock", mode.rawValue, "--ui-theme", "light"]
      if observesCover { arguments.append(AppLockUITestFixture.coverFlag) }
      let store = try XCTUnwrap(
        AppLockUITestFixture.makeRequestedStore(arguments: arguments))
      let fixture = try XCTUnwrap(store.appLockUITestFixture)
      let root = fixture.root
      addTeardownBlock {
        await MainActor.run { store.appLock.lock() }
        await store.appLock.waitForReadmission()
        try FileManager.default.removeItem(at: root)
      }
      let scene = store.appLock.registerScene(
        state: .active, at: ProcessInfo.processInfo.systemUptime)
      return (store, fixture, scene)
    }

    func testOnlyExactPairAdmitsAndDuplicateMalformedOrConflictingFlagsRefuse() {
      for mode in AppLockUITestFixture.Mode.allCases {
        XCTAssertEqual(
          AppLockUITestFixture.request(in: ["--ui-testing", "--ui-app-lock", mode.rawValue]),
          .admitted(mode))
      }
      let refused = [
        ["--ui-app-lock", "enabled-success"],
        ["--ui-testing", "--ui-app-lock"],
        ["--ui-testing", "--ui-app-lock", "unknown"],
        ["--ui-testing", "--ui-testing", "--ui-app-lock", "disabled"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-app-lock", "disabled"],
        ["--ui-testing", "--ui-app-lock=disabled"],
        ["--ui-testing", "--ui-app-lock-extra", "disabled"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-search-results"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-public-links", "populated"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-accessibility-probe", "neutral"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-theme"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-theme", "invalid"],
        ["--ui-testing", "--ui-app-lock", "disabled", "--ui-theme", "light", "--ui-theme", "dark"],
      ]
      for arguments in refused {
        XCTAssertEqual(AppLockUITestFixture.request(in: arguments), .refused)
      }
      XCTAssertEqual(AppLockUITestFixture.marker, "RaiunAppLockUITestFixture-v1")
    }

    func testAbsentRequestLeavesFactoryAndOrdinaryAdoptionUnchanged() {
      XCTAssertEqual(AppLockUITestFixture.request(in: []), .absent)
      XCTAssertNil(AppLockUITestFixture.makeRequestedStore(arguments: []))
      XCTAssertNil(AppLockUITestFixture.makeRequestedStore(arguments: ["--ui-testing"]))
      let store = AppStore()
      XCTAssertFalse(store.contentIsReady)
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      XCTAssertTrue(store.contentIsReady)
      XCTAssertEqual(store.items, UITestFiles.items)
    }

    func testCoverObservationRequiresExplicitPairAndDeduplicatesBeforeReadingFacts() throws {
      let flag = AppLockUITestFixture.coverFlag
      let pair = ["--ui-testing", "--ui-app-lock", "enabled-success"]
      XCTAssertEqual(AppLockUITestFixture.request(in: pair + [flag]), .admitted(.enabledSuccess))
      for arguments in [
        [flag], ["--ui-testing", flag], pair + [flag, flag], pair + [flag + "=1"],
        ["--ui-testing", "--ui-app-lock", "disabled", flag],
        ["--ui-testing", "--ui-app-lock", "enabled-cancel-then-success", flag],
      ] {
        XCTAssertEqual(AppLockUITestFixture.request(in: arguments), .refused)
      }
      let ordinary = try make(.enabledSuccess)
      XCTAssertFalse(
        ordinary.fixture.observeCover(.admitted, phase: .ready) {
          XCTFail("Disabled observation must not read view facts")
          return []
        })
      let observed = try make(.enabledSuccess, observesCover: true)
      XCTAssertLessThanOrEqual(AppLockUITestFixture.CoverReason.allCases.count, 16)
      for reason in AppLockUITestFixture.CoverReason.allCases {
        let stage: AppLockModalVisibility.RejectionStage? =
          reason == .modalUnavailable ? .initialContainment : nil
        XCTAssertTrue(
          observed.fixture.observeCover(reason, stage: stage, phase: .ready) {
            Array(repeating: true, count: 17)
          }
        )
        XCTAssertFalse(
          observed.fixture.observeCover(reason, stage: stage, phase: .ready) {
            XCTFail("A repeated reason must not read view facts or emit again")
            return []
          })
      }
      XCTAssertEqual(observed.fixture.authenticationEvaluations, 0)
      XCTAssertEqual(observed.fixture.accountReads, 0)
    }

    func testDistinctRejectionStagesAreRetainedAndCapPrecedesFactReads() throws {
      let observed = try make(.enabledSuccess, observesCover: true)
      XCTAssertFalse(
        observed.fixture.observeCover(.admitted, stage: .leafBounds, phase: .ready) {
          XCTFail("Only unavailable assessments can carry a rejection stage")
          return []
        })
      XCTAssertFalse(
        observed.fixture.observeCover(.modalUnavailable, phase: .ready) {
          XCTFail("Unavailable observations must name the actual rejection stage")
          return []
        })
      XCTAssertTrue(
        observed.fixture.observeCover(.admitted, phase: .ready) {
          Array(repeating: true, count: 17)
        })
      for stage in AppLockModalVisibility.RejectionStage.allCases {
        XCTAssertTrue(
          observed.fixture.observeCover(.modalUnavailable, stage: stage, phase: .ready) {
            Array(repeating: false, count: 17)
          })
      }
      let reasons: [AppLockUITestFixture.CoverReason] = [
        .windowOwner, .epochChanged, .sceneInactive, .readiness, .retirement,
      ]
      for reason in reasons {
        XCTAssertTrue(
          observed.fixture.observeCover(reason, phase: .ready) { Array(repeating: true, count: 17) }
        )
      }
      XCTAssertFalse(
        observed.fixture.observeCover(.modalPending, phase: .ready) {
          XCTFail("Sixteen distinct samples must exhaust the unchanged cap before reading facts")
          return []
        })
    }

    func testRefusedStoreCannotFallThroughToAdoptionCredentialsOrEffects() async throws {
      let store = try XCTUnwrap(
        AppLockUITestFixture.makeRequestedStore(arguments: [
          "--ui-testing", "--ui-app-lock", "not-a-mode",
        ]))
      XCTAssertNil(store.appLockUITestFixture)
      await store.restore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      XCTAssertFalse(store.contentIsReady)
      XCTAssertTrue(store.accounts.isEmpty)
      XCTAssertTrue(store.items.isEmpty)
      XCTAssertThrowsError(try store.appLock.captureAdmission())
      let connected = await store.connect(
        server: "https://example.invalid", username: "test", password: "test")
      XCTAssertFalse(connected)
      do {
        _ = try await store.network {
          XCTFail("Refused fixture must not start a network effect")
          return 1
        }
        XCTFail("Expected refusal")
      } catch {}
    }

    func testEnabledFixtureUsesCanonicalBootstrapAndOnlyFreshGrantPublishesFixedScope()
      async throws
    {
      let h = try make(.enabledSuccess)
      XCTAssertEqual(
        try h.fixture.settings.read(),
        AppLockPreferences(enabled: true, backgroundDelay: .immediate))
      h.store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      XCTAssertFalse(h.store.contentIsReady)
      await h.store.restore()
      XCTAssertEqual(h.store.appLock.phase, .locked)
      XCTAssertEqual(h.fixture.accountReads, 0)
      XCTAssertEqual(h.fixture.authenticationEvaluations, 0)
      XCTAssertTrue(h.store.items.isEmpty)
      h.store.appLock.requestUnlock(from: h.scene)
      await h.store.appLock.waitForReadmission()
      XCTAssertEqual(h.fixture.authenticationEvaluations, 1)
      XCTAssertEqual(h.fixture.accountReads, 1)
      XCTAssertTrue(h.store.contentIsReady)
      XCTAssertEqual(h.store.selectedAccount, UITestFiles.account)
      XCTAssertEqual(h.store.selectedSpace, UITestFiles.space)
      XCTAssertEqual(h.store.folder, UITestFiles.root)
      XCTAssertEqual(h.store.items, UITestFiles.items)
      let old = try h.store.appLock.captureAdmission()
      h.store.appLock.lock()
      XCTAssertTrue(h.store.items.isEmpty)
      XCTAssertThrowsError(try h.store.publishForAppLock(admission: old))
      XCTAssertFalse(h.store.appLock.accepts(old))
      XCTAssertEqual(h.fixture.accountReads, 1)
    }

    func testCancellationRequiresExplicitSecondRequestAndFreshAuthenticationContext() async throws {
      let h = try make(.enabledCancelThenSuccess)
      await h.store.restore()
      h.store.appLock.requestUnlock(from: h.scene)
      await h.store.appLock.waitForReadmission()
      XCTAssertEqual(h.store.appLock.phase, .locked)
      XCTAssertEqual(h.store.appLock.authenticationError, .cancelled)
      XCTAssertEqual(h.fixture.authenticationEvaluations, 1)
      XCTAssertEqual(h.fixture.authenticationContexts, 1)
      XCTAssertEqual(h.fixture.accountReads, 0)
      XCTAssertFalse(h.store.contentIsReady)
      h.store.appLock.requestUnlock(from: h.scene)
      await h.store.appLock.waitForReadmission()
      XCTAssertEqual(h.fixture.authenticationEvaluations, 2)
      XCTAssertEqual(h.fixture.authenticationContexts, 2)
      XCTAssertEqual(h.fixture.accountReads, 1)
      XCTAssertEqual(h.store.items, UITestFiles.items)
      let previous = try h.store.appLock.captureAdmission()
      h.store.appLock.lock()
      h.store.appLock.requestUnlock(from: h.scene)
      await h.store.appLock.waitForReadmission()
      XCTAssertEqual(h.fixture.authenticationEvaluations, 3)
      XCTAssertEqual(h.fixture.authenticationContexts, 3)
      XCTAssertEqual(h.fixture.accountReads, 2)
      XCTAssertFalse(h.store.appLock.accepts(previous))
    }

    func testDisabledAndEnabledInstancesKeepPrivateCanonicalStorageAndAuthoritySeparate()
      async throws
    {
      let disabled = try make(.disabled)
      let enabled = try make(.enabledSuccess)
      XCTAssertNotEqual(disabled.fixture.root, enabled.fixture.root)
      XCTAssertTrue(disabled.fixture.root.lastPathComponent.hasPrefix(AppLockUITestFixture.marker))
      XCTAssertEqual(try disabled.fixture.settings.read(), AppLockPreferences())
      XCTAssertTrue(try enabled.fixture.settings.read().enabled)
      await disabled.store.restore()
      await enabled.store.restore()
      XCTAssertTrue(disabled.store.contentIsReady)
      XCTAssertEqual(disabled.fixture.accountReads, 1)
      XCTAssertEqual(disabled.fixture.authenticationEvaluations, 0)
      XCTAssertEqual(disabled.store.items, UITestFiles.items)
      XCTAssertEqual(enabled.store.appLock.phase, .locked)
      XCTAssertEqual(enabled.fixture.accountReads, 0)
      XCTAssertEqual(enabled.fixture.authenticationEvaluations, 0)
      XCTAssertTrue(enabled.store.items.isEmpty)
      XCTAssertThrowsError(
        try enabled.store.appLock.require(disabled.store.appLock.captureAdmission()))
    }

    func testSynchronousSealCannotPublishFixtureScopeOrReviveItThroughOrdinaryAdoption()
      async throws
    {
      let h = try make(.disabled)
      var revoked = false
      let observer = h.store.objectWillChange.sink {
        if !revoked && h.store.selectedSpace == UITestFiles.space {
          revoked = true
          h.store.appLock.lock()
        }
      }
      await h.store.restore()
      XCTAssertTrue(revoked)
      XCTAssertFalse(h.store.contentIsReady)
      XCTAssertTrue(h.store.accounts.isEmpty)
      XCTAssertTrue(h.store.items.isEmpty)
      XCTAssertEqual(h.fixture.accountReads, 1)
      h.store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      XCTAssertFalse(h.store.contentIsReady)
      XCTAssertTrue(h.store.items.isEmpty)
      withExtendedLifetime(observer) {}
    }
  }
#endif
