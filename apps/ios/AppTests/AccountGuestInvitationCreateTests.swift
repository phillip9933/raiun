#if DEBUG
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountGuestInvitationCreateTests: XCTestCase {
    func testSampleCreateRefusesBeforeCredentialsOrOperationIncludingProductionFactory()
      async throws
    {
      let h = try GuestInvitationAppHarness(sample: true)
      let effects = FavoritesEffects()
      let receipt = h.receipt()
      do {
        _ = try await h.store.checkedGuestInvitationCreate(
          h.draft, context: h.source,
          authorization: { await effects.authorize() },
          create: { _ in
            _ = await effects.fetched()
            return receipt
          })
        XCTFail("Sample create acquired authority")
      } catch { XCTAssertEqual(error as? AccountGuestPermissionsError, .sampleAccount) }
      let production = h.store.guestInvitationCreateServices(
        context: h.source, canBegin: { true }, refresh: { _ in nil })
      do {
        _ = try await production.create(h.draft)
        XCTFail("Production service cannot fall back from a sample account to credentials/network")
      } catch { XCTAssertEqual(error as? AccountGuestPermissionsError, .sampleAccount) }
      let authorizations = await effects.authorizations
      let operations = await effects.snapshots
      XCTAssertEqual(authorizations, 0)
      XCTAssertEqual(operations, 0)
      XCTAssertEqual(h.store.items, [h.base.data.item])
      XCTAssertTrue(h.store.library.transfers.isEmpty)
    }

    func testCheckedCreateUsesRealCoreAndParserWithExactlyOneSyntheticPost() async throws {
      let h = try GuestInvitationAppHarness(allowsPost: true)
      let data = h.base.data
      let draft = h.draft
      let client = GuestInvitationCreateClient(
        account: data.cloud, metadataTransport: h.transport,
        permissionsTransport: h.transport, createTransport: h.transport)
      let receipt = try await h.store.checkedGuestInvitationCreate(
        draft, context: h.source,
        authorization: { .bearer("fixture-only") },
        create: { try await client.create(draft, for: data.item, in: data.space, credential: $0) })
      XCTAssertTrue(h.source.accepts(receipt, draft: draft))
      XCTAssertEqual(receipt.permission.email, "new.guest@example.test")
      let requests = await h.transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET", "POST"])
      XCTAssertEqual(h.store.items, [data.item])
      XCTAssertNil(h.store.message)
    }

    func testCredentialSuccessErrorLoadingOrCancellationCannotRehabilitateStaleCreate() async throws
    {
      for change in ["loading", "account", "credential-error", "cancel"] {
        let h = try GuestInvitationAppHarness()
        let gate = FileVersionsTestGate<AccessCredential>()
        let effects = FavoritesEffects()
        let receipt = h.receipt()
        let work = Task {
          try await h.store.checkedGuestInvitationCreate(
            h.draft, context: h.source,
            authorization: {
              let credential = await gate.value()
              if change == "credential-error" { throw CloudError.network }
              return credential
            },
            create: { _ in
              _ = await effects.fetched()
              return receipt
            })
        }
        try await fileVersionsWait { await gate.hasEntered() }
        switch change {
        case "loading": try h.store.beginRelocation(generation: h.store.contextGeneration)
        case "cancel": work.cancel()
        default: h.store.publishRelocationItems([], generation: h.store.contextGeneration)
        }
        await gate.release(.bearer("fixture-only"))
        do {
          _ = try await work.value
          XCTFail("Stale credential continuation started create")
        } catch {
          if change == "cancel" {
            XCTAssertTrue(error is CancellationError)
          } else {
            XCTAssertEqual(error as? AccountGuestPermissionsError, .unavailable)
          }
        }
        let operations = await effects.snapshots
        XCTAssertEqual(operations, 0)
      }
    }

    func testAcknowledgementAfterContextLossReturnsOnlyRedactedReconciliationReceipt() async throws
    {
      let h = try GuestInvitationAppHarness()
      let receipt = h.receipt()
      let gate = FileVersionsTestGate<GuestInvitationCreateReceipt>()
      let work = Task {
        try await h.store.checkedGuestInvitationCreate(
          h.draft, context: h.source,
          authorization: { .bearer("fixture-only") }, create: { _ in await gate.value() })
      }
      try await fileVersionsWait { await gate.hasEntered() }
      h.store.publishRelocationItems([], generation: h.store.contextGeneration)
      work.cancel()
      await gate.release(receipt)
      do {
        _ = try await work.value
        XCTFail("Late private acknowledgement escaped stale context")
      } catch {
        let late = try XCTUnwrap(error as? GuestInvitationLateAcknowledgement)
        XCTAssertEqual(late.target, GuestInvitationTarget(h.source))
        XCTAssertEqual(late.description, "GuestInvitationLateAcknowledgement(<redacted>)")
        XCTAssertFalse(String(reflecting: late).contains(h.draft.email))
        XCTAssertFalse(String(reflecting: late).contains(h.draft.email.lowercased()))
      }
    }

    func testEnteredPostUncertaintySurvivesAccountCancellationAndCannotBecomeUnavailable()
      async throws
    {
      let h = try GuestInvitationAppHarness()
      let gate = FileVersionsTestGate<Bool>()
      let work = Task {
        try await h.store.checkedGuestInvitationCreate(
          h.draft, context: h.source,
          authorization: { .bearer("fixture-only") },
          create: { _ in
            _ = await gate.value()
            throw GuestInvitationCreateError.outcomeUncertain
          })
      }
      try await fileVersionsWait { await gate.hasEntered() }
      h.store.adoptUITest(
        account: h.base.data.account, space: h.base.data.space, items: [], sampleMode: true)
      await h.store.selectAccount(h.base.data.account)
      await gate.release(true)
      do {
        _ = try await work.value
        XCTFail("Uncertain entered POST was lost after account change")
      } catch { XCTAssertEqual(error as? GuestInvitationCreateError, .outcomeUncertain) }
      let cancelled = await gate.observedCancellation()
      XCTAssertTrue(cancelled)
    }

    func testSharedPresentationDoesNotKeepItsAccountStoreAlive() throws {
      weak var released: AppStore?
      var controller: GuestInvitationCreateController?
      var presentationID: UUID?
      do {
        let h = try GuestInvitationAppHarness()
        released = h.store
        controller = h.model
        presentationID = h.source.sharing.id
        h.present()
      }
      XCTAssertNil(released)
      XCTAssertNil(controller?.notice(for: try XCTUnwrap(presentationID)))
    }
  }
#endif
