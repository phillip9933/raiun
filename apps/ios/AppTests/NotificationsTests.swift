#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountNotificationsTests: XCTestCase {
    func testSampleAccountRefusesBeforeCredentialOrNetworkAndPreservesFiles() async throws {
      let h = NotificationsTestHarness(sample: true)
      let context = try XCTUnwrap(h.store.notificationsContext())
      let network = NotificationsTestGate<[ServerNotification]>()
      let rows = h.rows
      do {
        _ = try await h.store.checkedNotifications(
          context: context, sceneIsActive: { h.active },
          authorization: {
            h.authorized = true
            return .bearer("synthetic-notification-test")
          }, list: { _ in await network.immediate(rows) })
        XCTFail("Sample mode must not acquire authorization")
      } catch { XCTAssertEqual(error as? AccountNotificationsError, .sampleAccount) }
      XCTAssertThrowsError(
        try h.store.notificationsServices(context: context, sceneIsActive: { h.active }))
      XCTAssertFalse(h.authorized)
      let entered = await network.hasEntered()
      XCTAssertFalse(entered)
      XCTAssertTrue(h.store.items.isEmpty)
      XCTAssertEqual(h.store.selectedSpace, h.space)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
      XCTAssertNil(AppStore().notificationsContext())
    }

    func testInactiveAndStaleOrByteDifferentAccountContextsNeverAuthorize() async throws {
      let h = NotificationsTestHarness()
      let context = try XCTUnwrap(h.store.notificationsContext())
      let alternate = SavedAccount(
        id: "cafe\u{0301}", server: h.account.server,
        username: h.account.username, displayName: h.account.displayName)
      for captured in [
        context,
        AccountSearchContext(account: h.account, generation: UUID()),
        AccountSearchContext(account: alternate, generation: h.store.contextGeneration),
      ] {
        h.active = captured.id != context.id
        do {
          _ = try await h.store.checkedNotifications(
            context: captured, sceneIsActive: { h.active },
            authorization: {
              h.authorized = true
              return .bearer("synthetic-notification-test")
            },
            list: { _ in
              XCTFail("Unavailable context reached network")
              return []
            })
          XCTFail("Unavailable context authorized")
        } catch {
          if captured.id == context.id {
            XCTAssertTrue(error is CancellationError)
          } else {
            XCTAssertEqual(error as? AccountNotificationsError, .unavailable)
          }
        }
      }
      XCTAssertFalse(h.authorized)
    }

    func testSceneAndAccountAreRecheckedAfterSuspendedCredentialsBeforeNetwork() async throws {
      for changeAccount in [false, true] {
        let h = NotificationsTestHarness()
        let context = try XCTUnwrap(h.store.notificationsContext())
        let credential = NotificationsTestGate<AccessCredential>()
        addTeardownBlock { await credential.release(.bearer("synthetic-notification-test")) }
        let network = NotificationsTestGate<[ServerNotification]>()
        let rows = h.rows
        let work = Task {
          try await h.store.checkedNotifications(
            context: context, sceneIsActive: { h.active },
            authorization: { await credential.value() },
            list: { _ in await network.immediate(rows) })
        }
        try await notificationsWait { await credential.hasEntered() }
        if changeAccount { h.changeAccount() } else { h.active = false }
        await credential.release(.bearer("synthetic-notification-test"))
        do {
          _ = try await work.value
          XCTFail("A retired credential must not start a request")
        } catch {
          if changeAccount {
            XCTAssertEqual(error as? AccountNotificationsError, .unavailable)
          } else {
            XCTAssertTrue(error is CancellationError)
          }
        }
        let entered = await network.hasEntered()
        XCTAssertFalse(entered)
      }
    }

    func testSceneAndAccountRefuseLateNetworkRecordsAndErrors() async throws {
      for changeAccount in [false, true] {
        let h = NotificationsTestHarness()
        let context = try XCTUnwrap(h.store.notificationsContext())
        let network = NotificationsTestGate<[ServerNotification]>()
        let work = Task {
          try await h.store.checkedNotifications(
            context: context, sceneIsActive: { h.active },
            authorization: { .bearer("synthetic-notification-test") },
            list: { _ in
              let rows = await network.value()
              if changeAccount { throw CloudError.http(403) }
              return rows
            })
        }
        addTeardownBlock { await network.release([]) }
        try await notificationsWait { await network.hasEntered() }
        if changeAccount { h.changeAccount() } else { h.active = false }
        await network.release(h.rows)
        do {
          _ = try await work.value
          XCTFail("A retired request must not return metadata")
        } catch {
          if changeAccount {
            XCTAssertEqual(error as? AccountNotificationsError, .unavailable)
          } else {
            XCTAssertTrue(error is CancellationError)
          }
        }
      }
    }

    func testPreCancelledReadNeverEntersAuthorization() async throws {
      let h = NotificationsTestHarness()
      let context = try XCTUnwrap(h.store.notificationsContext())
      let work = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await h.store.checkedNotifications(
          context: context, sceneIsActive: { true },
          authorization: {
            h.authorized = true
            return .bearer("synthetic-notification-test")
          }, list: { _ in [] })
      }
      do {
        _ = try await work.value
        XCTFail("Pre-cancelled work must not authorize")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertFalse(h.authorized)
    }
  }

  @MainActor
  final class NotificationsControllerTests: XCTestCase {
    func testLoadingRefreshAndEmptySuccessAreDistinctAndDiscardPriorRecords() async throws {
      let h = NotificationsTestHarness()
      let model = NotificationsController()
      model.enterActiveScene()
      let first = model.load(using: h.services { h.rows })
      await first?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertEqual(model.records, h.rows)
      let gate = NotificationsTestGate<[ServerNotification]>()
      addTeardownBlock { await gate.release([]) }
      let refresh = model.load(using: h.services { await gate.value() })
      XCTAssertEqual(model.phase, .loading)
      XCTAssertTrue(model.records.isEmpty)
      XCTAssertNil(model.failure)
      try await notificationsWait { await gate.hasEntered() }
      await gate.release([])
      await refresh?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.records.isEmpty)
      let failure = model.load(
        using: h.services {
          throw NSError(
            domain: "SyntheticPrivateError", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Do not expose this server detail"])
        })
      await failure?.value
      XCTAssertEqual(model.phase, .failed)
      XCTAssertTrue(model.records.isEmpty)
      XCTAssertEqual(
        model.failure,
        "Notifications could not be checked. Check your connection and account, then refresh.")
    }

    func testCancelAndExplicitRefreshRejectOldCompletionAndDuplicateLoads() async throws {
      let h = NotificationsTestHarness()
      let model = NotificationsController()
      model.enterActiveScene()
      let gate = NotificationsTestGate<[ServerNotification]>()
      addTeardownBlock { await gate.release([]) }
      let old = model.load(using: h.services { await gate.value() })
      try await notificationsWait { await gate.hasEntered() }
      XCTAssertNil(
        model.load(
          using: h.services {
            XCTFail("Duplicate read entered service")
            return []
          }))
      model.cancel()
      XCTAssertEqual(model.phase, .cancelled)
      XCTAssertTrue(model.records.isEmpty)
      let fresh = model.load(using: h.services { [] })
      await fresh?.value
      await gate.release(h.rows)
      await old?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.records.isEmpty)
    }

    func testStorePublicationClearsLoadedPrivateRecordsSynchronously() async throws {
      let h = NotificationsTestHarness()
      let context = try XCTUnwrap(h.store.notificationsContext())
      let model = NotificationsController()
      model.enterActiveScene()
      let real = try h.store.notificationsServices(
        context: context, sceneIsActive: { model.sceneIsActive })
      let work = model.load(
        using: NotificationsServices(
          current: real.current, invalidations: real.invalidations, list: { h.rows }))
      await work?.value
      XCTAssertEqual(model.records, h.rows)
      h.changeAccount()
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertTrue(model.records.isEmpty)
      XCTAssertFalse(model.sceneIsActive)
      XCTAssertNil(model.failure)
      model.enterActiveScene()
      XCTAssertFalse(model.sceneIsActive)
    }

    func testSceneExitRefusesLateFailureAndCannotReopenTheSameOwner() async throws {
      let h = NotificationsTestHarness()
      let model = NotificationsController()
      model.enterActiveScene()
      let gate = NotificationsTestGate<Bool>()
      addTeardownBlock { await gate.release(false) }
      let old = model.load(
        using: h.services {
          _ = await gate.value()
          throw CloudError.http(403)
        })
      try await notificationsWait { await gate.hasEntered() }
      model.invalidate()
      await gate.release(true)
      await old?.value
      // Retired controls cannot make the terminal owner eligible for a later active callback.
      model.cancel()
      model.openingFailed(AccountNotificationsError.sampleAccount)
      model.enterActiveScene()
      XCTAssertNil(model.load(using: h.services { h.rows }))
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertTrue(model.records.isEmpty)
      XCTAssertNil(model.failure)
      XCTAssertFalse(model.sceneIsActive)
    }

    func testReentrantObserversCannotStartClosedWorkOrRestoreLoadedMetadata() async throws {
      let h = NotificationsTestHarness()
      for invalidationPhase in [NotificationsController.Phase.loading, .loaded] {
        let model = NotificationsController()
        model.enterActiveScene()
        let observer = model.objectWillChange.sink {
          if model.phase == invalidationPhase { model.invalidate() }
        }
        let work = model.load(
          using: h.services {
            if invalidationPhase == .loading {
              XCTFail("Loading observer already closed this read")
            }
            return h.rows
          })
        if invalidationPhase == .loading { XCTAssertNil(work) }
        await work?.value
        XCTAssertEqual(model.phase, .unavailable)
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertNil(model.failure)
        observer.cancel()
      }
    }
  }

  @MainActor
  private final class NotificationsTestHarness {
    let store = AppStore()
    let account = SavedAccount(
      id: "caf\u{e9}", server: URL(string: "https://cloud.example.invalid")!,
      username: "fixture", displayName: "Sample")
    var active = true
    var authorized = false
    private let changes = PassthroughSubject<Void, Never>()
    var space: CloudSpace {
      CloudSpace(
        id: "space", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/root"),
        rootItemID: "root")
    }
    var rows: [ServerNotification] {
      [
        ServerNotification(
          id: "notification", subject: "Subject <plain>", message: "Message {plain}",
          recordedAt: Date(timeIntervalSince1970: 10), isShare: true)
      ]
    }
    init(sample: Bool = false) {
      store.adoptUITest(account: account, space: space, items: [], sampleMode: sample)
    }
    func changeAccount() {
      let other = SavedAccount(
        id: "other", server: account.server, username: "other", displayName: "Other")
      store.adoptUITest(account: other, space: space, items: [], sampleMode: false)
    }
    func services(
      _ list: @escaping @MainActor () async throws -> [ServerNotification]
    ) -> NotificationsServices {
      NotificationsServices(
        current: { self.active }, invalidations: changes.eraseToAnyPublisher(), list: list)
    }
  }

  private actor NotificationsTestGate<Value: Sendable> {
    private var entered = false
    private var continuation: CheckedContinuation<Value, Never>?
    func value() async -> Value {
      entered = true
      return await withCheckedContinuation { continuation = $0 }
    }
    func immediate(_ value: Value) -> Value {
      entered = true
      return value
    }
    func hasEntered() -> Bool { entered }
    func release(_ value: Value) {
      continuation?.resume(returning: value)
      continuation = nil
    }
  }

  @MainActor
  private func notificationsWait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
      guard ContinuousClock.now < deadline else { throw NotificationsTestWaitError.timeout }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  private enum NotificationsTestWaitError: Error { case timeout }
#endif
