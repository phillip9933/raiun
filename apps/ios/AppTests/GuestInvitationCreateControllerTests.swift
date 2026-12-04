#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class GuestInvitationCreateControllerTests: XCTestCase {
    func testAcknowledgedInvitationRefreshesRealReadAndConfirmsExactRecordWithoutMailClaim()
      async throws
    {
      let h = try GuestInvitationAppHarness()
      let form = try await h.form()
      let effects = GuestInvitationAppEffects()
      let receipt = h.receipt()
      let work = h.model.send(
        h.draft, form: form,
        using: h.services(
          create: { _ in
            effects.creates += 1
            await h.transport.setGuests([receipt.permission])
            return receipt
          },
          refresh: { boundary in
            effects.refreshes += 1
            effects.read = try? await h.freshRead(boundary: boundary)
            return effects.read
          }))
      await work?.value
      XCTAssertEqual(effects.creates, 1)
      XCTAssertEqual(effects.refreshes, 1)
      XCTAssertFalse(h.model.busy)
      XCTAssertFalse(h.model.needsRefresh(for: h.source.sharing.id))
      XCTAssertTrue(
        h.model.canInvite(presentationID: h.source.sharing.id, readID: effects.read?.id))
      XCTAssertTrue(
        h.model.notice(for: h.source.sharing.id)?.contains("Email delivery is not confirmed")
          == true)
      XCTAssertFalse(h.model.notice(for: h.source.sharing.id)?.contains(h.draft.email) == true)
      XCTAssertNil(
        h.model.send(
          h.draft, form: form,
          using: h.services(create: { _ in
            XCTFail("Consumed form cannot send twice")
            return receipt
          })))
    }

    func testMissingAcknowledgedRowHoldsRefreshRequirementUntilExactFreshMatch() async throws {
      let h = try GuestInvitationAppHarness()
      let form = try await h.form()
      let receipt = h.receipt()
      let effects = GuestInvitationAppEffects()
      await h.model.send(
        h.draft, form: form,
        using: h.services(
          create: { _ in
            effects.creates += 1
            return receipt
          },
          refresh: { boundary in
            effects.read = try? await h.freshRead(boundary: boundary)
            return effects.read
          }))?.value
      XCTAssertTrue(h.model.needsRefresh(for: h.source.sharing.id))
      XCTAssertFalse(
        h.model.canInvite(presentationID: h.source.sharing.id, readID: effects.read?.id))
      XCTAssertNil(h.model.openForm(presentationID: h.source.sharing.id, readID: effects.read?.id))
      for altered in [
        GuestPermission(
          id: receipt.permission.id, email: "other@example.test", roles: receipt.permission.roles,
          expirationDateTime: nil),
        GuestPermission(
          id: receipt.permission.id, email: receipt.permission.email,
          roles: receipt.permission.roles, expirationDateTime: "2027-02-01T12:00:00Z"),
      ] {
        await h.transport.setGuests([altered])
        let mismatch = try await h.freshRead()
        h.model.observed(mismatch, presentationID: h.source.sharing.id)
        XCTAssertTrue(h.model.needsRefresh(for: h.source.sharing.id))
      }
      await h.transport.setGuests([receipt.permission])
      let read = try await h.freshRead()
      h.model.observed(read, presentationID: h.source.sharing.id)
      XCTAssertFalse(h.model.needsRefresh(for: h.source.sharing.id))
      XCTAssertEqual(effects.creates, 1)
    }

    func testDelayedAcknowledgementCannotBeClearedByReadStartedBeforeSettlementAcrossReopen()
      async throws
    {
      let h = try GuestInvitationAppHarness()
      let form = try await h.form()
      let receipt = h.receipt()
      let gate = FileVersionsTestGate<GuestInvitationCreateReceipt>()
      let effects = GuestInvitationAppEffects()
      let work = h.model.send(
        h.draft, form: form,
        using: h.services(create: { _ in
          effects.creates += 1
          return await gate.value()
        }))
      try await fileVersionsWait { await gate.hasEntered() }
      let oldBoundary = h.model.inventoryBoundary
      h.model.close(presentationID: h.source.sharing.id)
      XCTAssertTrue(h.model.busy)
      XCTAssertNil(h.model.notice(for: h.source.sharing.id))
      let sharing = try XCTUnwrap(h.store.sharingContext(for: h.base.data.item))
      let reopened = try XCTUnwrap(h.store.guestPermissionsContext(for: sharing))
      h.present(reopened)
      let tooEarly = try await h.freshRead(context: reopened, boundary: oldBoundary)
      h.model.observed(tooEarly, presentationID: sharing.id)
      XCTAssertNil(h.model.openForm(presentationID: sharing.id, readID: tooEarly.id))
      await gate.release(receipt)
      await work?.value
      XCTAssertFalse(h.model.busy)
      XCTAssertNotEqual(h.model.inventoryBoundary, oldBoundary)
      h.model.observed(tooEarly, presentationID: sharing.id)
      XCTAssertTrue(h.model.needsRefresh(for: sharing.id))
      await h.transport.setGuests([receipt.permission])
      let fresh = try await h.freshRead(context: reopened)
      h.model.observed(fresh, presentationID: sharing.id)
      XCTAssertFalse(h.model.needsRefresh(for: sharing.id))
      XCTAssertNotNil(h.model.openForm(presentationID: sharing.id, readID: fresh.id))
      XCTAssertEqual(effects.creates, 1)
    }

    func testUncertaintyRequiresManualFreshInventoryAndNeverAutomaticallyResends() async throws {
      let h = try GuestInvitationAppHarness()
      let form = try await h.form()
      let effects = GuestInvitationAppEffects()
      await h.model.send(
        h.draft, form: form,
        using: h.services(
          create: { _ in
            effects.creates += 1
            throw GuestInvitationCreateError.outcomeUncertain
          },
          refresh: { _ in
            effects.refreshes += 1
            return nil
          }))?.value
      XCTAssertTrue(h.model.needsRefresh(for: h.source.sharing.id))
      XCTAssertEqual(effects.refreshes, 0)
      let fresh = try await h.freshRead()
      h.model.observed(fresh, presentationID: h.source.sharing.id)
      XCTAssertFalse(h.model.needsRefresh(for: h.source.sharing.id))
      XCTAssertTrue(
        h.model.notice(for: h.source.sharing.id)?.contains("remains unconfirmed") == true)
      XCTAssertEqual(effects.creates, 1)
    }

    func testDifferentTargetCannotRetireReceiptWithoutItsOwnFreshCheckedInventory() async throws {
      let h = try GuestInvitationAppHarness()
      let form = try await h.form()
      await h.model.send(
        h.draft, form: form,
        using: h.services(create: { _ in throw GuestInvitationCreateError.outcomeUncertain }))?
        .value
      let other = try GuestInvitationAppHarness()
      h.model.present(using: other.store.guestPermissionsServices(context: other.source))
      let wrong = GuestInventoryObservation(
        id: UUID(), mutationBoundary: h.model.inventoryBoundary, listing: try await h.listing())
      h.model.observed(wrong, presentationID: other.source.sharing.id)
      XCTAssertFalse(h.model.canInvite(presentationID: other.source.sharing.id, readID: wrong.id))
      let own = try await other.freshRead(boundary: h.model.inventoryBoundary)
      h.model.observed(own, presentationID: other.source.sharing.id)
      XCTAssertTrue(h.model.canInvite(presentationID: other.source.sharing.id, readID: own.id))
      XCTAssertNil(h.model.notice(for: other.source.sharing.id))
    }

    func testDismissedFormAndSynchronousCancelCannotStartOperationOrReviveOldSelection()
      async throws
    {
      let h = try GuestInvitationAppHarness()
      let old = try await h.form()
      let receipt = h.receipt()
      XCTAssertNil(h.model.openForm(presentationID: h.source.sharing.id, readID: old.readID))
      h.model.dismissForm(old.id)
      XCTAssertNil(
        h.model.send(
          h.draft, form: old,
          using: h.services(create: { _ in
            XCTFail("Dismissed form started operation")
            return receipt
          })))
      let read = try await h.freshRead()
      h.model.observed(read, presentationID: h.source.sharing.id)
      let form = try XCTUnwrap(
        h.model.openForm(presentationID: h.source.sharing.id, readID: read.id))
      let observer = h.model.objectWillChange.sink { if h.model.busy { h.model.cancel() } }
      defer { observer.cancel() }
      let work = h.model.send(
        h.draft, form: form,
        using: h.services(create: { _ in
          XCTFail("Synchronous cancellation must refuse before service entry")
          return receipt
        }))
      await work?.value
      XCTAssertFalse(h.model.busy)
      XCTAssertTrue(h.model.needsRefresh(for: h.source.sharing.id))
      XCTAssertFalse(h.model.formIsCurrent(form))
    }
  }
#endif
