#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AppLockHeldOperation {
    private var continuation: CheckedContinuation<Void, Never>?
    let entered: XCTestExpectation

    init(_ entered: XCTestExpectation) { self.entered = entered }

    func wait() async {
      await withCheckedContinuation {
        continuation = $0
        entered.fulfill()
      }
    }

    func release() {
      continuation?.resume()
      continuation = nil
    }
  }

  @MainActor
  final class AppLockHostedHarness {
    @MainActor
    final class AuthenticationContext {
      var reply: DeviceAuthenticationCompletion?
      var invalidations = 0
      var onInvalidate: (@MainActor () -> Void)?

      func driver() -> DeviceAuthenticationTestDriver {
        DeviceAuthenticationTestDriver(
          canEvaluate: { _ in nil },
          evaluate: { _, _, reply in self.reply = reply },
          invalidate: {
            self.invalidations += 1
            self.onInvalidate?()
          })
      }
    }

    @MainActor
    final class Content {
      var reads = 0
      var accounts: [SavedAccount]
      init(_ accounts: [SavedAccount]) { self.accounts = accounts }
    }

    @MainActor
    final class Authentication {
      var contexts: [AuthenticationContext] = []
      func next() -> DeviceAuthenticationTestDriver {
        let context = AuthenticationContext()
        contexts.append(context)
        return context.driver()
      }
    }

    let root: URL
    let settings: AppLockPreferencesStore
    let access: AppLockController
    let scene: AppLockSceneState.ID
    let library: FileLibrary
    let store: AppStore
    let content: Content
    let authentication = Authentication()

    init(
      _ test: XCTestCase, enabled: Bool = false,
      delay: AppLockPolicy.BackgroundDelay = .immediate, accounts: [SavedAccount] = [],
      protectedDataAvailable: Bool = true, reportFailureAfterWrite: Bool = false
    ) throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "raiun-lock-controller-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let root = root
      test.addTeardownBlock { try FileManager.default.removeItem(at: root) }
      settings = AppLockPreferencesStore(testRoot: root.appendingPathComponent("settings"))
      try settings.write(AppLockPreferences(enabled: enabled, backgroundDelay: delay))
      let authentication = authentication
      access = AppLockController(
        testSettings: AppLockPreferencesStore(
          testRoot: root.appendingPathComponent("settings"),
          reportFailureAfterWrite: reportFailureAfterWrite),
        authentication: DeviceAuthentication(testDriver: { authentication.next() }),
        protectedDataAvailable: protectedDataAvailable)
      scene = access.registerScene(state: .active, at: ProcessInfo.processInfo.systemUptime)
      let files = root.appendingPathComponent("files", isDirectory: true)
      try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
      library = FileLibrary(access: access, storageRoot: files)
      content = Content(accounts)
      let content = content
      store = AppStore(
        testLibrary: library,
        testAccounts: {
          content.reads += 1
          return content.accounts
        })
    }

    func activate(at time: TimeInterval) async {
      access.sceneChanged(scene, to: .active, at: time)
      await access.waitForReadmission()
    }

    func succeed() throws {
      try XCTUnwrap(authentication.contexts.last?.reply)(.success(()))
    }
  }

  @MainActor
  final class AppLockControllerTests: XCTestCase {
    func testColdEnabledBootstrapDoesNotRestoreUntilCurrentNativeResultAndPreparation() async throws
    {
      let h = try AppLockHostedHarness(self, enabled: true)
      XCTAssertEqual(AppLockController.testMarker, "RaiunAppLockControllerHostedFixture-v1")
      XCTAssertThrowsError(try h.access.captureAdmission())
      await h.store.restore()
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertEqual(h.content.reads, 0)
      XCTAssertTrue(h.store.accounts.isEmpty)
      h.access.requestUnlock(from: h.scene)
      XCTAssertEqual(h.access.phase, .authenticating)
      XCTAssertEqual(h.content.reads, 0)
      try h.succeed()
      await h.access.waitForReadmission()
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertNoThrow(try h.access.captureAdmission())
    }

    func testInvalidSettingsCannotRestoreContentOrAdoptReadyDisabledFixture() async throws {
      let h = try AppLockHostedHarness(self)
      let file = h.root.appendingPathComponent("settings/AppLock/settings.json")
      try Data("{\"version\":99}".utf8).write(
        to: file, options: [.atomic, .completeFileProtection])
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      await h.store.restore()
      XCTAssertEqual(h.access.phase, .blocked)
      XCTAssertEqual(h.content.reads, 0)
      XCTAssertThrowsError(try h.access.captureAdmission())
      h.store.adoptUITest(account: UITestFiles.account, space: UITestFiles.space, items: [])
      XCTAssertTrue(h.store.accounts.isEmpty)
      XCTAssertFalse(h.access.contentIsReady)
    }

    func testReadyDisabledSealClosesBeforeSynchronousObserversAndOwnerPublication() throws {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      let old = try store.appLock.captureAdmission()
      var observations = 0
      let observer = store.appLock.objectWillChange.sink {
        observations += 1
        XCTAssertFalse(store.appLock.contentIsReady)
        do {
          _ = try store.appLock.captureAdmission()
          XCTFail("A synchronous lock observer must not acquire admission.")
        } catch {
          XCTAssertEqual(error as? AppLockAccessError, .unavailable)
        }
        XCTAssertFalse(store.appLock.accepts(old))
        XCTAssertTrue(store.library.transfers.isEmpty)
        XCTAssertTrue(store.library.offline.isEmpty)
        XCTAssertTrue(store.accounts.isEmpty)
      }
      store.appLock.lock()
      XCTAssertGreaterThan(observations, 0)
      withExtendedLifetime(observer) {}
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      XCTAssertFalse(store.appLock.contentIsReady)
      XCTAssertTrue(store.accounts.isEmpty)
    }

    func testAuthenticationGrantCannotBypassRetiringWorkBeforeContentReady() async throws {
      let h = try AppLockHostedHarness(self, enabled: true, accounts: [UITestFiles.account])
      await h.store.restore()
      h.access.requestUnlock(from: h.scene)
      try h.succeed()
      await h.access.waitForReadmission()
      let old = try h.access.captureAdmission()
      let held = AppLockHeldOperation(expectation(description: "Owned work started"))
      let id = try XCTUnwrap(
        h.library.enqueueAccountTask(accountID: UITestFiles.account.id) {
          await held.wait()
        })
      let started = await XCTWaiter().fulfillment(of: [held.entered], timeout: 3)
      XCTAssertEqual(started, .completed)
      h.access.lock()
      let waiting = expectation(description: "Readmission is draining")
      var signalled = false
      let observer = h.access.objectWillChange.sink {
        if h.access.phase == .draining && !signalled {
          signalled = true
          waiting.fulfill()
        }
      }
      h.access.requestUnlock(from: h.scene)
      try h.succeed()
      let draining = await XCTWaiter().fulfillment(of: [waiting], timeout: 3)
      XCTAssertEqual(draining, .completed)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertThrowsError(try h.access.captureAdmission())
      held.release()
      await h.access.waitForReadmission()
      await h.library.waitForAccountTask(id)
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertFalse(h.access.accepts(old))
      withExtendedLifetime(observer) {}
    }

    func testGraceReentryPreparesAgainWithoutRevivingPermitsOrReauthenticating() async throws {
      let h = try AppLockHostedHarness(self, enabled: true, delay: .oneMinute)
      await h.store.restore()
      h.access.requestUnlock(from: h.scene)
      try h.succeed()
      await h.access.waitForReadmission()
      let old = try h.access.captureAdmission()
      let time = ProcessInfo.processInfo.systemUptime + 10
      h.access.sceneChanged(h.scene, to: .background, at: time)
      XCTAssertFalse(h.access.contentIsReady)
      await h.activate(at: time + 59)
      XCTAssertTrue(h.access.contentIsReady)
      XCTAssertEqual(h.authentication.contexts.count, 1)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertFalse(h.access.accepts(old))
    }

    func testInactiveSuccessIsBufferedButTrueBackgroundDiscardsIt() async throws {
      for background in [false, true] {
        let h = try AppLockHostedHarness(self, enabled: true)
        await h.store.restore()
        h.access.requestUnlock(from: h.scene)
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        try h.succeed()
        XCTAssertEqual(h.content.reads, 0)
        XCTAssertFalse(h.access.contentIsReady)
        let time = ProcessInfo.processInfo.systemUptime + 10
        if background { h.access.sceneChanged(h.scene, to: .background, at: time) }
        await h.activate(at: time + 1)
        await h.access.waitForReadmission()
        XCTAssertEqual(h.access.contentIsReady, !background)
        XCTAssertEqual(h.content.reads, background ? 0 : 1)
      }
    }

    func testDefaultOffKeepsAdmissionAcrossOrdinaryOAuthStyleLifecycle() async throws {
      let h = try AppLockHostedHarness(self)
      await h.store.restore()
      let admission = try h.access.captureAdmission()
      h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
      XCTAssertTrue(h.access.accepts(admission))
      let time = ProcessInfo.processInfo.systemUptime + 10
      h.access.sceneChanged(h.scene, to: .background, at: time)
      XCTAssertTrue(h.access.accepts(admission))
      await h.activate(at: time + 1)
      XCTAssertTrue(h.access.accepts(admission))
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertTrue(h.authentication.contexts.isEmpty)
    }

    func testSynchronousAuthenticationObserverCannotStartOrOrphanPrompt() async throws {
      for lock in [false, true] {
        let h = try AppLockHostedHarness(self, enabled: true)
        await h.store.restore()
        var intercepted = false
        let observer = h.access.objectWillChange.sink {
          if h.access.phase == .authenticating && !intercepted {
            intercepted = true
            if lock {
              h.access.lock()
            } else {
              h.access.sceneChanged(
                h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
            }
          }
        }
        h.access.requestUnlock(from: h.scene)
        XCTAssertEqual(h.access.phase, .locked)
        XCTAssertTrue(h.authentication.contexts.isEmpty)
        XCTAssertEqual(h.content.reads, 0)
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        await h.activate(at: ProcessInfo.processInfo.systemUptime + 10)
        XCTAssertTrue(h.authentication.contexts.isEmpty)
        h.access.requestUnlock(from: h.scene)
        XCTAssertEqual(h.authentication.contexts.count, 1)
        h.access.lock()
        withExtendedLifetime(observer) {}
      }
    }

    func testQueuedSuccessCannotChangeThePhaseAfterANewerExplicitLock() async throws {
      let h = try AppLockHostedHarness(self, enabled: true)
      await h.store.restore()
      h.access.requestUnlock(from: h.scene)
      try h.succeed()
      h.access.lock()
      await h.access.waitForReadmission()
      XCTAssertEqual(h.access.phase, .locked)
      XCTAssertFalse(h.access.contentIsReady)
      XCTAssertEqual(h.content.reads, 0)
      h.access.requestUnlock(from: h.scene)
      XCTAssertEqual(h.authentication.contexts.count, 2)
    }
  }
#endif
