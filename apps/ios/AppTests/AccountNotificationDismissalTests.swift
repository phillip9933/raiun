#if DEBUG
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountNotificationDismissalTests: XCTestCase {
    func testSampleGlobalAndInactiveRefuseBeforeAuthorizationOrNetwork() async throws {
      for sample in [true, false] {
        let h = NotificationDismissalHarness(sample: sample)
        let context = h.context
        if sample {
          XCTAssertThrowsError(
            try h.store.notificationDismissalServices(context: context, sceneIsActive: { true }))
        }
        for id in ["deprovision", "selected"] {
          do {
            try await h.store.checkedNotificationDismissal(
              [id], context: context, sceneIsActive: { id == "deprovision" },
              authorization: {
                h.authorizations += 1
                return .bearer("fixture-only")
              },
              dismiss: { _ in
                XCTFail("Denied context reached dismissal")
                throw CloudError.network
              })
            XCTFail("Denied context authorized")
          } catch {
            XCTAssertTrue(
              error is AccountNotificationsError || error is ServerNotificationDismissalError
                || error is CancellationError)
          }
        }
        XCTAssertEqual(h.authorizations, 0)
        XCTAssertTrue(h.store.items.isEmpty)
        XCTAssertEqual(h.store.selectedSpace, h.space)
      }
    }

    func testCurrentSelectionUsesRealCoreFreshGetAndOneDelete() async throws {
      let h = NotificationDismissalHarness()
      let transport = NotificationDismissalTestTransport()
      let client = h.client(transport)
      let account = CloudAccount(
        id: h.account.id, server: h.account.server, displayName: h.account.displayName)
      try await h.store.checkedNotificationDismissal(
        ["selected"], context: h.context, sceneIsActive: { true },
        authorization: {
          h.authorizations += 1
          return .bearer("fixture-only")
        },
        dismiss: {
          try await client.dismiss(
            ServerNotificationDismissalSelection(account: account, ids: ["selected"]),
            credential: $0)
        })
      XCTAssertEqual(h.authorizations, 1)
      let methods = await transport.methods()
      XCTAssertEqual(methods, ["GET", "DELETE"])
    }

    func testBulkUsesOneExactDeleteEvenWhenFreshInboxHasMoreRows() async throws {
      let h = NotificationDismissalHarness()
      let ids = ["reviewed-second", "reviewed-first"]
      let transport = NotificationDismissalTestTransport(
        inboxIDs: ["reviewed-first", "deprovision", "reviewed-second", "arrived-later"])
      let client = h.client(transport)
      let account = CloudAccount(
        id: h.account.id, server: h.account.server, displayName: h.account.displayName)
      try await h.store.checkedNotificationDismissal(
        ids, context: h.context, sceneIsActive: { true },
        authorization: {
          h.authorizations += 1
          return .bearer("fixture-only")
        },
        dismiss: {
          try await client.dismiss(
            ServerNotificationDismissalSelection(account: account, ids: ids), credential: $0)
        })
      XCTAssertEqual(h.authorizations, 1)
      let methods = await transport.methods()
      let deleted = try await transport.deletedSelection()
      XCTAssertEqual(methods, ["GET", "DELETE"])
      XCTAssertEqual(deleted, ids)
    }

    func testAccountLoadingAndSceneChangeDuringCredentialCannotEnterNetwork() async throws {
      for kind in 0..<3 {
        let h = NotificationDismissalHarness()
        let context = h.context
        let gate = NotificationDismissalGate<AccessCredential>()
        addTeardownBlock { await gate.release(.bearer("fixture-only")) }
        let transport = NotificationDismissalTestTransport()
        let client = h.client(transport)
        let account = CloudAccount(
          id: h.account.id, server: h.account.server, displayName: h.account.displayName)
        let work = Task {
          try await h.store.checkedNotificationDismissal(
            ["selected"], context: context, sceneIsActive: { h.active },
            authorization: { await gate.value() },
            dismiss: {
              try await client.dismiss(
                ServerNotificationDismissalSelection(account: account, ids: ["selected"]),
                credential: $0)
            })
        }
        try await notificationDismissalWait { await gate.hasEntered() }
        if kind == 0 {
          h.changeAccount()
        } else if kind == 1 {
          h.active = false
        } else {
          try h.store.beginRelocation(generation: context.generation)
        }
        await gate.release(.bearer("fixture-only"))
        do {
          try await work.value
          XCTFail("Old credential started dismissal")
        } catch { XCTAssertTrue(error is AccountNotificationsError || error is CancellationError) }
        let methods = await transport.methods()
        XCTAssertTrue(methods.isEmpty)
      }
    }

    func testLateAcknowledgementOrUncertaintyCannotBecomeKnownCancellationAfterAccountLoss()
      async throws
    {
      for uncertain in [false, true] {
        let h = NotificationDismissalHarness()
        let context = h.context
        let gate = NotificationDismissalGate<ServerNotificationDismissalReceipt>()
        let transport = NotificationDismissalTestTransport()
        let client = h.client(transport)
        let account = CloudAccount(
          id: h.account.id, server: h.account.server, displayName: h.account.displayName)
        let receipt = try await client.dismiss(
          ServerNotificationDismissalSelection(account: account, ids: ["selected"]),
          credential: .bearer("fixture-only"))
        addTeardownBlock { await gate.release(receipt) }
        let work = Task {
          try await h.store.checkedNotificationDismissal(
            ["selected"], context: context, sceneIsActive: { h.active },
            authorization: { .bearer("fixture-only") },
            dismiss: { _ in
              let returned = await gate.value()
              if uncertain { throw ServerNotificationDismissalError.outcomeUncertain }
              return returned
            })
        }
        try await notificationDismissalWait { await gate.hasEntered() }
        h.changeAccount()
        work.cancel()
        await gate.release(receipt)
        do {
          try await work.value
          XCTFail("Retired acknowledgement returned success")
        } catch { XCTAssertEqual(error as? ServerNotificationDismissalError, .outcomeUncertain) }
      }
    }

    func testWrongAcknowledgedSelectionCannotPublishSuccess() async throws {
      let h = NotificationDismissalHarness()
      let transport = NotificationDismissalTestTransport()
      let client = h.client(transport)
      let account = CloudAccount(
        id: h.account.id, server: h.account.server, displayName: h.account.displayName)
      let receipt = try await client.dismiss(
        ServerNotificationDismissalSelection(account: account, ids: ["selected"]),
        credential: .bearer("fixture-only"))
      do {
        try await h.store.checkedNotificationDismissal(
          ["different"], context: h.context, sceneIsActive: { true },
          authorization: { .bearer("fixture-only") }, dismiss: { _ in receipt })
        XCTFail("Wrong row acknowledgement accepted")
      } catch { XCTAssertEqual(error as? ServerNotificationDismissalError, .outcomeUncertain) }
    }

    func testServiceFactoryDoesNotRetainStoreWhileWaitingForPresentation() throws {
      let account = SavedAccount(
        id: "fixture", server: URL(string: "https://notifications.example.invalid")!,
        username: "fixture", displayName: "Synthetic")
      let space = CloudSpace(
        id: "space", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/root"), rootItemID: "root")
      weak var released: AppStore?
      let services: NotificationDismissalServices
      do {
        let store = AppStore()
        released = store
        store.adoptUITest(account: account, space: space, items: [], sampleMode: false)
        let context = try XCTUnwrap(store.notificationsContext())
        services = try store.notificationDismissalServices(
          context: context, sceneIsActive: { true })
      }
      XCTAssertNil(released)
      XCTAssertFalse(services.current())
    }
  }
#endif
