#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountGuestPermissionMutationTests: XCTestCase {
    func testRealCoreUpdateAndRevokeUseFreshSourceAndOnlyExplicitMutation() async throws {
      for revoke in [false, true] {
        let h = try GuestManagementHarness(allowsWrites: true)
        let form = try await h.form(revoking: revoke)
        let draft =
          revoke
          ? nil : GuestPermissionUpdateDraft(roleID: form.roles[0].id, expirationDateTime: nil)
        let client = h.client
        let expected = form.expected
        let item = h.base.data.item
        let space = h.base.data.space
        let effects = GuestManagementEffects()
        let receipt = try await h.base.store.checkedGuestPermissionMutation(
          form.expected, draft: draft, context: h.source, sceneIsActive: { true },
          authorization: {
            effects.calls += 1
            return .bearer("fixture-only")
          },
          mutate: { credential in
            if let draft {
              return try await client.update(
                expected, to: draft, for: item, in: space, credential: credential)
            }
            return try await client.revoke(expected, for: item, in: space, credential: credential)
          })
        XCTAssertTrue(h.source.accepts(receipt, expected: form.expected, draft: draft))
        XCTAssertEqual(effects.calls, 1)
        let methods = await h.transport.recorded()
        XCTAssertEqual(
          methods.filter { $0 == "PATCH" || $0 == "DELETE" }, [revoke ? "DELETE" : "PATCH"])
        XCTAssertFalse(methods.contains("POST"))
      }
    }

    func testSampleAndInactiveRefuseBeforeCredentials() async throws {
      for sample in [false, true] {
        let h = try GuestManagementHarness(sample: sample)
        let listing = try await h.read()
        let expected = try XCTUnwrap(listing.listing.guests.first)
        let effects = GuestManagementEffects()
        do {
          _ = try await h.base.store.checkedGuestPermissionMutation(
            expected, draft: nil, context: h.source, sceneIsActive: { false },
            authorization: {
              effects.calls += 1
              return .bearer("fixture-only")
            },
            mutate: { _ in
              XCTFail("Denied mutation entered network")
              throw CloudError.network
            })
          XCTFail("Denied mutation authorized")
        } catch {
          XCTAssertTrue(error is AccountGuestPermissionsError || error is CancellationError)
        }
        XCTAssertEqual(effects.calls, 0)
      }
    }

    func testSceneAndLoadingChangesDuringCredentialRefuseNetwork() async throws {
      for loading in [false, true] {
        let h = try GuestManagementHarness()
        let form = try await h.form(revoking: true)
        let effects = GuestManagementEffects()
        let gate = GuestManagementGate<AccessCredential>()
        addTeardownBlock { await gate.release(.bearer("fixture-only")) }
        let task = Task {
          try await h.base.store.checkedGuestPermissionMutation(
            form.expected, draft: nil, context: h.source,
            sceneIsActive: { effects.active }, authorization: { await gate.value() },
            mutate: { _ in
              XCTFail("Retired credential entered mutation")
              throw CloudError.network
            })
        }
        try await guestManagementWait { await gate.hasEntered() }
        if loading {
          try h.base.store.beginRelocation(generation: h.source.sharing.session.generation)
        } else {
          effects.active = false
        }
        await gate.release(.bearer("fixture-only"))
        do {
          _ = try await task.value
          XCTFail("Retired scope returned success")
        } catch {
          XCTAssertTrue(error is AccountGuestPermissionsError || error is CancellationError)
        }
      }
    }

    func testLateAcknowledgementAndUncertaintySurviveSceneLoss() async throws {
      for uncertain in [false, true] {
        let h = try GuestManagementHarness()
        let form = try await h.form(revoking: true)
        let receipt = h.receipt(form, draft: nil)
        let effects = GuestManagementEffects()
        let gate = GuestManagementGate<GuestPermissionMutationReceipt>()
        addTeardownBlock { await gate.release(receipt) }
        let task = Task {
          try await h.base.store.checkedGuestPermissionMutation(
            form.expected, draft: nil, context: h.source,
            sceneIsActive: { effects.active }, authorization: { .bearer("fixture-only") },
            mutate: { _ in
              let receipt = await gate.value()
              if uncertain { throw GuestPermissionMutationError.outcomeUncertain }
              return receipt
            })
        }
        try await guestManagementWait { await gate.hasEntered() }
        effects.active = false
        task.cancel()
        await gate.release(receipt)
        do {
          _ = try await task.value
          XCTFail("Late write became success")
        } catch { XCTAssertEqual(error as? GuestPermissionMutationError, .outcomeUncertain) }
      }
    }
  }

  @MainActor
  final class GuestPermissionManagementControllerTests: XCTestCase {
    func testCancelFormAndStaleNonceNeverMutateAndAcceptedRevokeIsOneShot() async throws {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: true)
      let effects = GuestManagementEffects()
      let service = h.services { _, _ in
        effects.calls += 1
        return h.receipt(form, draft: nil)
      }
      h.model.dismissForm(form)
      XCTAssertNil(h.model.send(form, draft: nil, using: service))
      XCTAssertEqual(effects.calls, 0)
      let fresh = try await h.form(revoking: true)
      let task = try XCTUnwrap(h.model.send(fresh, draft: nil, using: service))
      XCTAssertTrue(h.model.busy)
      XCTAssertNil(h.model.send(fresh, draft: nil, using: service))
      await task.value
      XCTAssertEqual(effects.calls, 1)
      XCTAssertTrue(h.model.needsRefresh(id: h.source.sharing.id))
      h.model.close(id: h.source.sharing.id)
    }

    func testNoncooperativeCloseReopenAndEarlyReadCannotClearUncertainty() async throws {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: true)
      let gate = GuestManagementGate<GuestPermissionMutationReceipt>()
      let receipt = h.receipt(form, draft: nil)
      addTeardownBlock { await gate.release(receipt) }
      let task = try XCTUnwrap(
        h.model.send(form, draft: nil, using: h.services { _, _ in await gate.value() }))
      try await guestManagementWait { await gate.hasEntered() }
      let old = h.model.inventoryBoundary
      h.model.close(id: h.source.sharing.id)
      XCTAssertTrue(h.model.busy)
      let effects = GuestManagementEffects()
      let drain = Task {
        effects.drainStarted = true
        await h.base.store.guestInvitations.drain()
        effects.drained = true
      }
      try await guestManagementWait { effects.drainStarted }
      XCTAssertFalse(effects.drained)
      h.model.present(using: h.base.store.guestPermissionsServices(context: h.source))
      let read = try await h.read()
      h.model.observed(read, id: h.source.sharing.id, boundary: old)
      await gate.release(receipt)
      await task.value
      await drain.value
      XCTAssertTrue(effects.drained)
      XCTAssertFalse(h.model.busy)
      XCTAssertNotEqual(old, h.model.inventoryBoundary)
      h.model.observed(read, id: h.source.sharing.id, boundary: old)
      XCTAssertTrue(h.model.needsRefresh(id: h.source.sharing.id))
      h.model.observed(read, id: h.source.sharing.id, boundary: h.model.inventoryBoundary)
      XCTAssertTrue(h.model.needsRefresh(id: h.source.sharing.id))
      let empty = GuestPermissionsListing(
        accountID: read.listing.accountID, server: read.listing.server,
        space: read.listing.space, item: read.listing.item, guests: [], roles: read.listing.roles)
      h.model.observed(
        GuestInventoryObservation(id: UUID(), mutationBoundary: UUID(), listing: empty),
        id: h.source.sharing.id, boundary: h.model.inventoryBoundary)
      XCTAssertFalse(h.model.needsRefresh(id: h.source.sharing.id))
      h.model.close(id: h.source.sharing.id)
    }

    func testAcknowledgedUpdateRequiresExactGuestRoleExpiryAndCannotTreatMissingRowAsSuccess()
      async throws
    {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: false)
      let draft = GuestPermissionUpdateDraft(roleID: form.roles[0].id, expirationDateTime: nil)
      let task = try XCTUnwrap(
        h.model.send(
          form, draft: draft, using: h.services { _, _ in h.receipt(form, draft: draft) }))
      await task.value
      let read = try await h.read()
      for rows in [[], read.listing.guests] {
        let listing = GuestPermissionsListing(
          accountID: read.listing.accountID, server: read.listing.server,
          space: read.listing.space, item: read.listing.item, guests: rows,
          roles: read.listing.roles)
        h.model.observed(
          GuestInventoryObservation(id: UUID(), mutationBoundary: UUID(), listing: listing),
          id: h.source.sharing.id, boundary: h.model.inventoryBoundary)
        XCTAssertTrue(h.model.needsRefresh(id: h.source.sharing.id))
      }
      let updated = try XCTUnwrap(h.receipt(form, draft: draft).updated)
      let matching = GuestPermissionsListing(
        accountID: read.listing.accountID, server: read.listing.server,
        space: read.listing.space, item: read.listing.item, guests: [updated],
        roles: read.listing.roles)
      h.model.observed(
        GuestInventoryObservation(id: UUID(), mutationBoundary: UUID(), listing: matching),
        id: h.source.sharing.id, boundary: h.model.inventoryBoundary)
      XCTAssertFalse(h.model.needsRefresh(id: h.source.sharing.id))
      h.model.close(id: h.source.sharing.id)
    }

    func testReentrantCloseAndOtherOperationBusyGuardNeverStartMutation() async throws {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: true)
      let effects = GuestManagementEffects()
      let service = h.services(
        canBegin: { false },
        { _, _ in
          effects.calls += 1
          return h.receipt(form, draft: nil)
        })
      XCTAssertNil(h.model.send(form, draft: nil, using: service))
      let wrongSource = try h.base.context()
      XCTAssertNil(
        h.model.send(
          form, draft: nil,
          using: GuestPermissionMutationServices(
            context: wrongSource, current: { true }, canBegin: { true },
            mutate: { _, _ in
              effects.calls += 1
              return h.receipt(form, draft: nil)
            })))
      let observer = h.model.objectWillChange.sink {
        if h.model.busy { h.model.close(id: h.source.sharing.id) }
      }
      let task = try XCTUnwrap(
        h.model.send(
          form, draft: nil,
          using: h.services { _, _ in
            effects.calls += 1
            return h.receipt(form, draft: nil)
          }))
      await task.value
      observer.cancel()
      XCTAssertEqual(effects.calls, 0)
      XCTAssertFalse(h.model.busy)
      h.model.close(id: h.source.sharing.id)
    }

    func testScopedReceiptCapacityRefusesWithoutEvictionAndCanReconcileOldTarget() async throws {
      let h = try GuestManagementHarness()
      let original = try await h.read()
      let guest = try XCTUnwrap(original.listing.guests.first)
      let model = GuestPermissionManagementController()
      var scopes: [GuestPermissionsContext] = []
      for index in 0...GuestPermissionManagementController.maximumReceipts {
        let account = SavedAccount(
          id: "target-\(index)", server: h.base.data.server, username: "fixture",
          displayName: "Synthetic")
        let source = GuestPermissionsContext(
          sharing: ItemSharingContext(
            session: AccountSearchContext(account: account, generation: UUID()),
            item: h.base.data.item, space: h.base.data.space), folder: h.source.folder)
        scopes.append(source)
        let listing = GuestPermissionsListing(
          accountID: account.id, server: account.server,
          space: h.base.data.space, item: h.base.data.item, guests: [guest],
          roles: original.listing.roles)
        model.present(
          using: GuestPermissionsServices(
            context: source, current: { true }, canBegin: { true },
            invalidations: Empty<Void, Never>().eraseToAnyPublisher(), list: { listing }))
        let read = GuestInventoryObservation(id: UUID(), mutationBoundary: UUID(), listing: listing)
        model.observed(read, id: source.sharing.id, boundary: model.inventoryBoundary)
        if index == GuestPermissionManagementController.maximumReceipts {
          XCTAssertFalse(model.canChoose(guest, id: source.sharing.id, readID: read.id))
          XCTAssertTrue(model.notice(id: source.sharing.id)?.contains("limit is full") == true)
        } else {
          let form = try XCTUnwrap(
            model.open(guest, id: source.sharing.id, readID: read.id, revoking: true))
          let receipt = GuestPermissionMutationReceipt(
            accountID: account.id, server: account.server,
            space: h.base.data.space, item: h.base.data.item, action: .revoke, previous: guest,
            updated: nil)
          let task = try XCTUnwrap(
            model.send(
              form, draft: nil,
              using: GuestPermissionMutationServices(
                context: source, current: { true }, canBegin: { true }, mutate: { _, _ in receipt })
            ))
          await task.value
        }
        model.close(id: source.sharing.id)
      }
      let first = scopes[0]
      let empty = GuestPermissionsListing(
        accountID: first.sharing.session.account.id, server: h.base.data.server,
        space: h.base.data.space, item: h.base.data.item, guests: [], roles: original.listing.roles)
      model.present(
        using: GuestPermissionsServices(
          context: first, current: { true }, canBegin: { true },
          invalidations: Empty<Void, Never>().eraseToAnyPublisher(), list: { empty }))
      XCTAssertTrue(model.needsRefresh(id: first.sharing.id))
      model.observed(
        GuestInventoryObservation(id: UUID(), mutationBoundary: UUID(), listing: empty),
        id: first.sharing.id, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.needsRefresh(id: first.sharing.id))
      model.close(id: first.sharing.id)
    }
  }

  @MainActor
  final class GuestPermissionEditModelTests: XCTestCase {
    func testExactKeepRemoveSetExpiryAndOneShotReview() async throws {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: false)
      let model = GuestPermissionEditModel()
      model.setRole(form.roles[0].id)
      let now = Date(timeIntervalSince1970: 1_700_000_000)
      XCTAssertEqual(
        model.draft(form, now: now)?.expirationDateTime, form.expected.expirationDateTime)
      model.setMode(.remove)
      XCTAssertNil(model.draft(form, now: now)?.expirationDateTime)
      model.setMode(.set)
      model.setDate(Date(timeIntervalSince1970: 1_800_000_000))
      model.prepare(form, now: now)
      let review = try XCTUnwrap(model.review)
      XCTAssertNotNil(model.consume(review.id, context: form, now: now))
      XCTAssertNil(model.consume(review.id, context: form, now: now))
      XCTAssertTrue(model.roleID.isEmpty)
      h.model.close(id: h.source.sharing.id)
    }

    func testUnknownRoleAndExpiredKeptExpiryRefuseWithoutSilentConversion() async throws {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: false)
      let model = GuestPermissionEditModel()
      model.setRole("11111111-2222-3333-4444-555555555555")
      XCTAssertNil(model.draft(form))
      model.setRole(form.roles[0].id)
      XCTAssertNil(model.draft(form, now: Date(timeIntervalSince1970: 2_000_000_000)))
      model.setMode(.remove)
      XCTAssertNotNil(model.draft(form, now: Date(timeIntervalSince1970: 2_000_000_000)))
      h.model.close(id: h.source.sharing.id)
    }

    func testEditingInvalidatesReviewBeforePublishedObserversCanConsumeIt() async throws {
      let h = try GuestManagementHarness()
      let form = try await h.form(revoking: false)
      let model = GuestPermissionEditModel()
      model.setRole(form.roles[0].id)
      model.setMode(.remove)
      model.prepare(form)
      let review = try XCTUnwrap(model.review)
      let observer = model.objectWillChange.sink {
        XCTAssertNil(model.consume(review.id, context: form))
      }
      model.setRole("")
      observer.cancel()
      XCTAssertNil(model.review)
      h.model.close(id: h.source.sharing.id)
    }
  }
#endif
