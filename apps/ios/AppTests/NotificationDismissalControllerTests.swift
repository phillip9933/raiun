#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class NotificationDismissalControllerTests: XCTestCase {
    func testOnlyFreshExplicitNamedConfirmationCanStartOnceAndNeverSendsOnCancel() async throws {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let id = UUID()
      model.present(
        id: id,
        using: h.services { selected in
          XCTAssertEqual(selected, ["selected"])
          h.authorizations += 1
        })
      XCTAssertFalse(model.canSelect(h.row, id: id))
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.canSelect(h.row, id: id))
      let global = NotificationDismissalHarness.rows(["deprovision"])[0]
      XCTAssertFalse(model.canSelect(global, id: id))
      model.choose(h.row, id: id)
      let cancelled = try XCTUnwrap(model.confirmation(id: id))
      guard case .notification(let record) = cancelled.selection else {
        return XCTFail("Expected one selected notification")
      }
      XCTAssertEqual(record.subject, "Named notice <literal>")
      model.dismissConfirmation(id: id)
      XCTAssertNil(model.confirm(cancelled.id, id: id))
      XCTAssertEqual(h.authorizations, 0)
      model.choose(h.row, id: id)
      let chosen = try XCTUnwrap(model.confirmation(id: id))
      let task = try XCTUnwrap(model.confirm(chosen.id, id: id))
      XCTAssertTrue(model.busy)
      XCTAssertNil(model.confirm(chosen.id, id: id))
      await task.value
      XCTAssertEqual(h.authorizations, 1)
      XCTAssertFalse(model.busy)
      XCTAssertFalse(model.canSelect(h.row, id: id))
      XCTAssertTrue(model.notice(id: id)?.contains("acknowledged") == true)
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: id))
      model.observed([], id: id, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.notice(id: id)?.contains("latest inbox") == true)
      model.close(id: id)
    }

    func testBulkIncludesOnlyReviewedDismissibleIDsAndRequiresFullReconciliation() async throws {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let id = UUID()
      let reviewed = NotificationDismissalHarness.rows(["first", "deprovision", "second"])
      let newArrival = NotificationDismissalHarness.rows(["arrived-later"])[0]
      model.present(
        id: id,
        using: h.services { ids in
          XCTAssertEqual(ids, ["first", "second"])
          h.authorizations += 1
        })
      XCTAssertFalse(model.canSelectAll(id: id))
      model.observed([reviewed[1]], id: id, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelectAll(id: id))
      model.observed(reviewed, id: id, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.canSelectAll(id: id))
      model.chooseAll(id: id)
      let review = try XCTUnwrap(model.confirmation(id: id))
      XCTAssertEqual(review.selection.ids, ["first", "second"])
      let oldBoundary = model.inventoryBoundary
      let task = try XCTUnwrap(model.confirm(review.id, id: id))
      XCTAssertNil(model.confirm(review.id, id: id))
      await task.value
      XCTAssertTrue(model.hasAcknowledgement(id: id))
      model.observed([newArrival], id: id, boundary: oldBoundary)
      XCTAssertFalse(model.canSelectAll(id: id))
      model.observed([reviewed[2], newArrival], id: id, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelectAll(id: id))
      XCTAssertTrue(model.notice(id: id)?.contains("still appear") == true)
      model.observed([reviewed[1], newArrival], id: id, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.canSelectAll(id: id))
      XCTAssertEqual(h.authorizations, 1)
    }

    func testBulkRefreshInvalidatesReviewAndRequestLimitRefusesWholeBatch() throws {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let id = UUID()
      model.present(id: id, using: h.services { _ in XCTFail("Sent an unreviewed batch") })
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      model.chooseAll(id: id)
      let old = try XCTUnwrap(model.confirmation(id: id))
      let largeIDs = (0..<300).map { String(repeating: "a", count: 1_000) + String($0) }
      let rows = NotificationDismissalHarness.rows(largeIDs)
      model.observed(rows, id: id, boundary: model.inventoryBoundary)
      XCTAssertNil(model.confirm(old.id, id: id))
      XCTAssertFalse(model.canSelectAll(id: id))
      XCTAssertTrue(model.canSelect(rows[0], id: id))
      model.chooseAll(id: id)
      XCTAssertNil(model.confirmation(id: id))
    }

    func testDismissedNoncooperativeWriteHoldsBusyAndOldReadCannotReconcileAfterReopen()
      async throws
    {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let gate = NotificationDismissalGate<Bool>()
      addTeardownBlock { await gate.release(true) }
      let oldID = UUID()
      model.present(id: oldID, using: h.services { _ in _ = await gate.value() })
      model.observed([h.row], id: oldID, boundary: model.inventoryBoundary)
      model.choose(h.row, id: oldID)
      let chosen = try XCTUnwrap(model.confirmation(id: oldID))
      let task = try XCTUnwrap(model.confirm(chosen.id, id: oldID))
      try await notificationDismissalWait { await gate.hasEntered() }
      let oldBoundary = model.inventoryBoundary
      model.close(id: oldID)
      XCTAssertTrue(model.busy)
      XCTAssertNil(model.confirmation(id: oldID))
      XCTAssertNil(model.notice(id: oldID))
      let newID = UUID()
      model.present(id: newID, using: h.services())
      model.observed([], id: newID, boundary: oldBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: newID))
      await gate.release(true)
      await task.value
      await model.drain()
      XCTAssertFalse(model.busy)
      XCTAssertNotEqual(oldBoundary, model.inventoryBoundary)
      XCTAssertTrue(model.notice(id: newID)?.contains("may have completed") == true)
      model.observed([], id: newID, boundary: oldBoundary)
      XCTAssertTrue(model.notice(id: newID)?.contains("may have completed") == true)
      model.observed([], id: newID, boundary: model.inventoryBoundary, reconcile: false)
      XCTAssertTrue(model.notice(id: newID)?.contains("may have completed") == true)
      model.observed([h.row], id: newID, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: newID))
      let other = NotificationDismissalHarness.rows(["other"])[0]
      model.observed([other], id: newID, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.canSelect(other, id: newID))
      model.close(id: newID)
    }

    func testUncertainFailureNeedsExplicitPostTerminalAbsenceAndNeverRefreshesOrRetriesItself()
      async throws
    {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let id = UUID()
      model.present(
        id: id,
        using: h.services { _ in
          h.authorizations += 1
          throw ServerNotificationDismissalError.outcomeUncertain
        })
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      model.choose(h.row, id: id)
      let selected = try XCTUnwrap(model.confirmation(id: id))
      let task = try XCTUnwrap(model.confirm(selected.id, id: id))
      await task.value
      XCTAssertEqual(h.authorizations, 1)
      XCTAssertFalse(model.hasAcknowledgement(id: id))
      XCTAssertFalse(model.canSelect(h.row, id: id))
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: id))
      XCTAssertEqual(h.authorizations, 1)
      model.close(id: id)
    }

    func testSynchronousCloseBeforeTaskStartsCancelsWithoutServiceAndStillNeedsFreshRead()
      async throws
    {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let id = UUID()
      model.present(id: id, using: h.services { _ in h.authorizations += 1 })
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      model.choose(h.row, id: id)
      let selected = try XCTUnwrap(model.confirmation(id: id))
      let observer = model.objectWillChange.sink {
        if model.busy { model.close(id: id) }
      }
      let task = try XCTUnwrap(model.confirm(selected.id, id: id))
      await task.value
      observer.cancel()
      XCTAssertEqual(h.authorizations, 0)
      XCTAssertFalse(model.busy)
      let fresh = UUID()
      model.present(id: fresh, using: h.services())
      XCTAssertFalse(model.canSelect(h.row, id: fresh))
      model.observed([h.row], id: fresh, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.canSelect(h.row, id: fresh))
      model.close(id: fresh)
    }

    func testSourceInvalidationAndRefreshClearConfirmationSynchronouslyWithoutAutoSend()
      async throws
    {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let id = UUID()
      model.present(id: id, using: h.services { _ in h.authorizations += 1 })
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      model.choose(h.row, id: id)
      let old = try XCTUnwrap(model.confirmation(id: id))
      model.willRefresh(id: id)
      XCTAssertNil(model.confirmation(id: id))
      XCTAssertNil(model.confirm(old.id, id: id))
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      model.choose(h.row, id: id)
      h.changes.send()
      XCTAssertNil(model.confirmation(id: id))
      XCTAssertFalse(model.canSelect(h.row, id: id))
      XCTAssertEqual(h.authorizations, 0)
    }

    func testSettledReceiptIsScopedToExactAccountAndPreservedWhenAnotherAccountWrites() async throws
    {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      let first = h.context
      let alternatives = [
        SavedAccount(
          id: "other", server: h.account.server, username: h.account.username, displayName: "Other"),
        SavedAccount(
          id: h.account.id, server: URL(string: "https://other.example.invalid/install")!,
          username: h.account.username, displayName: "Other"),
        SavedAccount(
          id: h.account.id, server: h.account.server, username: "other", displayName: "Other"),
      ]
      for context in [first]
        + alternatives.map({ AccountSearchContext(account: $0, generation: UUID()) })
      {
        let id = UUID()
        model.present(id: id, using: h.services(context: context))
        model.observed([h.row], id: id, boundary: model.inventoryBoundary)
        XCTAssertTrue(model.canSelect(h.row, id: id))
        model.choose(h.row, id: id)
        let selected = try XCTUnwrap(model.confirmation(id: id))
        let task = try XCTUnwrap(model.confirm(selected.id, id: id))
        await task.value
        model.close(id: id)
      }
      let id = UUID()
      let renamed = SavedAccount(
        id: h.account.id, server: h.account.server, username: h.account.username,
        displayName: "Renamed")
      model.present(
        id: id,
        using: h.services(context: AccountSearchContext(account: renamed, generation: UUID())))
      model.observed([h.row], id: id, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: id))
      XCTAssertTrue(model.notice(id: id)?.contains("still appears") == true)
      model.close(id: id)
    }

    func testFullReceiptCapacityRefusesNewWriteWithoutEvictionAndAllowsExistingReconciliation()
      async throws
    {
      let h = NotificationDismissalHarness()
      let model = h.store.notificationDismissals
      var contexts: [AccountSearchContext] = []
      for index in 0..<NotificationDismissalController.maximumReceipts {
        let context = AccountSearchContext(
          account: SavedAccount(
            id: "account-\(index)", server: h.account.server, username: "fixture",
            displayName: "Synthetic"), generation: UUID())
        contexts.append(context)
        let id = UUID()
        model.present(id: id, using: h.services(context: context))
        model.observed([h.row], id: id, boundary: model.inventoryBoundary)
        model.choose(h.row, id: id)
        let selected = try XCTUnwrap(model.confirmation(id: id))
        let task = try XCTUnwrap(model.confirm(selected.id, id: id))
        await task.value
        model.close(id: id)
      }
      let denied = UUID()
      model.present(id: denied, using: h.services())
      model.observed([h.row], id: denied, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: denied))
      XCTAssertTrue(model.notice(id: denied)?.contains("limit is full") == true)
      let recovery = UUID()
      model.present(id: recovery, using: h.services(context: contexts[0]))
      model.observed([h.row], id: recovery, boundary: model.inventoryBoundary)
      XCTAssertFalse(model.canSelect(h.row, id: recovery))
      model.observed([], id: recovery, boundary: model.inventoryBoundary)
      model.present(id: denied, using: h.services())
      model.observed([h.row], id: denied, boundary: model.inventoryBoundary)
      XCTAssertTrue(model.canSelect(h.row, id: denied))
      model.close(id: denied)
    }

    func testReadCallbackCannotObserveLoadedRecordsAfterSynchronousInvalidation() async throws {
      let h = NotificationDismissalHarness()
      let reader = NotificationsController()
      reader.enterActiveScene()
      let observer = reader.objectWillChange.sink {
        if reader.phase == .loaded { reader.invalidate() }
      }
      let task = reader.load(
        using: NotificationsServices(
          current: { h.active }, invalidations: h.changes.eraseToAnyPublisher(), list: { [h.row] }
        ), onLoaded: { _ in h.authorizations += 1 })
      await task?.value
      observer.cancel()
      XCTAssertEqual(reader.phase, .unavailable)
      XCTAssertTrue(reader.records.isEmpty)
      XCTAssertEqual(h.authorizations, 0)
    }
  }
#endif
