#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountTrashPurgeTests: XCTestCase {
    func testRestoreReviewCannotReuseAnEarlierActivationOfItsOwnerScene() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let lock = h.store.appLock
      _ = lock.registerScene(state: .active, at: 0)
      let scene = lock.registerScene(state: .active, at: 0)
      let owner = try TrashRestoreOwner(scene: scene, appLock: lock)
      XCTAssertTrue(owner.isCurrent(in: lock))

      lock.sceneChanged(scene, to: .inactive, at: 1)
      lock.sceneChanged(scene, to: .active, at: 2)
      XCTAssertTrue(h.store.trashContextIsCurrent(context))
      XCTAssertFalse(owner.isCurrent(in: lock))
      XCTAssertThrowsError(
        try h.store.checkedTrashRestore(
          context: context, owner: owner,
          authorization: {
            XCTFail("A stale review requested a credential")
            return .bearer("synthetic")
          },
          restore: { _, _, _ in XCTFail("A stale review dispatched restore") }))
      XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
    }

    func testRestoreOwnerRetirementWhileAwaitingCredentialsNeverBeginsPreflight() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let lock = h.store.appLock
      _ = lock.registerScene(state: .active, at: 0)
      let scene = lock.registerScene(state: .active, at: 0)
      let owner = try TrashRestoreOwner(scene: scene, appLock: lock)
      let authorization = TrashTestGate<AccessCredential>()
      let task = try h.store.checkedTrashRestore(
        context: context, owner: owner, authorization: { await authorization.value() },
        restore: { _, _, _ in XCTFail("A retired scene entered restore preflight") })
      try await trashWait { await authorization.hasEntered() }

      lock.sceneChanged(scene, to: .inactive, at: 1)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .restoring)
      XCTAssertTrue(h.store.trashContextIsCurrent(context))
      await authorization.release(.bearer("synthetic"))
      await task.value
      let cancelled = await authorization.observedCancellation()
      XCTAssertTrue(cancelled)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .restoreStopped)
    }

    func testRetiringTheOwnerDuringRestorePreflightPreventsMove() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let lock = h.store.appLock
      _ = lock.registerScene(state: .active, at: 0)
      let scene = lock.registerScene(state: .active, at: 0)
      let owner = try TrashRestoreOwner(scene: scene, appLock: lock)
      let preflight = TrashTestGate<Bool>()
      let task = try h.store.checkedTrashRestore(
        context: context, owner: owner, authorization: { .bearer("synthetic") },
        restore: { _, beforeMove, requireCurrent in
          try await requireCurrent()
          _ = await preflight.value()
          try await beforeMove()
          XCTFail("A retired scene reached the MOVE boundary")
        })
      try await trashWait { await preflight.hasEntered() }

      lock.unregisterScene(scene, at: 1)
      XCTAssertTrue(h.store.trashContextIsCurrent(context))
      await preflight.release(true)
      await task.value
      XCTAssertEqual(h.store.trashPurges.state(for: context), .restoreStopped)
    }

    func testUnrelatedSceneRetirementDoesNotBlockAnAdmittedRestore() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let lock = h.store.appLock
      let scene = lock.registerScene(state: .active, at: 0)
      let other = lock.registerScene(state: .active, at: 0)
      let owner = try TrashRestoreOwner(scene: scene, appLock: lock)
      let preflight = TrashTestGate<Bool>()
      let task = try h.store.checkedTrashRestore(
        context: context, owner: owner, authorization: { .bearer("synthetic") },
        restore: { _, beforeMove, requireCurrent in
          _ = await preflight.value()
          try await beforeMove()
          try await requireCurrent()
        })
      try await trashWait { await preflight.hasEntered() }

      lock.unregisterScene(other, at: 1)
      XCTAssertTrue(owner.isCurrent(in: lock))
      await preflight.release(true)
      await task.value
      XCTAssertEqual(h.store.trashPurges.state(for: context), .restored)
    }

    func testRestoreAndPermanentDeletionShareOneRefreshBarrier() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let coordinator = h.store.trashPurges
      let stale = try coordinator.beginRead(context)
      let oldRevision = coordinator.revision
      let task = try coordinator.start(
        context: context, selected: 1, restoring: true, current: { true },
        invalidations: Empty(completeImmediately: false).eraseToAnyPublisher(),
        operation: { dispatch, acknowledge in
          dispatch()
          acknowledge()
        })
      XCTAssertEqual(coordinator.state(for: context), .restoring)
      XCTAssertThrowsError(try Self.start(h, context: context))
      await task.value
      XCTAssertEqual(coordinator.state(for: context), .restored)
      XCTAssertThrowsError(try coordinator.finishRead(stale))
      XCTAssertThrowsError(try Self.start(h, context: context))
      try await Self.refresh(h, context: context)
      XCTAssertNotEqual(oldRevision, coordinator.revision)
      XCTAssertEqual(coordinator.state(for: context), .ready)
    }

    func testInterruptedRestoreCannotReplayOrFallThroughToPurge() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let coordinator = h.store.trashPurges
      for dispatched in [false, true] {
        let task = try coordinator.start(
          context: context, selected: 1, restoring: true, current: { true },
          invalidations: Empty(completeImmediately: false).eraseToAnyPublisher(),
          operation: { dispatch, _ in
            if dispatched { dispatch() }
            throw CancellationError()
          })
        await task.value
        XCTAssertEqual(
          coordinator.state(for: context), dispatched ? .restoreUnconfirmed : .restoreStopped)
        XCTAssertThrowsError(try Self.start(h, context: context))
        try await Self.refresh(h, context: context)
      }
    }

    func testSampleRefusesBeforeAuthorizationOrPurgeAndLeavesNoBarrier() throws {
      let h = TrashTestHarness()
      h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: true)
      let context = try XCTUnwrap(h.store.trashContext())
      let gate = TrashTestGate<TrashPurgeAcknowledgement>()
      XCTAssertThrowsError(
        try h.store.checkedTrashPurge(
          h.entry(), listing: h.listing(entries: [h.entry()]), context: context,
          authorization: {
            XCTFail("Sample credentials requested")
            return .bearer("synthetic")
          },
          purge: { _ in await gate.value() })
      ) {
        XCTAssertEqual($0 as? AccountTrashError, .sampleAccount)
      }
      XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
      XCTAssertThrowsError(
        try h.store.permanentlyDeleteTrash(
          h.entry(), listing: h.listing(entries: [h.entry()]), context: context))
    }

    func testDismissedAuthorizationRetainsActualTaskAndBlocksReopenUntilFreshRead() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let authorization = TrashTestGate<AccessCredential>()
      let purge = TrashTestGate<TrashPurgeAcknowledgement>()
      let task = try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: context,
        authorization: { await authorization.value() }, purge: { _ in await purge.value() })
      try await trashWait { await authorization.hasEntered() }
      h.store.trashPurges.cancel(context: context)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .running)
      XCTAssertThrowsError(try h.store.trashPurges.beginRead(context))
      XCTAssertThrowsError(try Self.start(h, context: context))
      await authorization.release(.bearer("synthetic"))
      await task.value
      let dispatched = await purge.hasEntered()
      XCTAssertFalse(dispatched)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .stopped)
      XCTAssertThrowsError(try Self.start(h, context: context))
      try await Self.refresh(h, context: context)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
    }

    func testAccountChangeAndLateAcknowledgementCannotReleasePendingTaskOrSilentlyRetry()
      async throws
    {
      let h = TrashTestHarness()
      let old = try XCTUnwrap(h.store.trashContext())
      let gate = TrashTestGate<TrashPurgeAcknowledgement>()
      let task = try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: old,
        authorization: { .bearer("synthetic") }, purge: { _ in await gate.value() })
      try await trashWait { await gate.hasEntered() }
      h.store.adoptUITest(account: h.otherAccount, space: h.space, items: [], sampleMode: false)
      h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: false)
      let reopened = try XCTUnwrap(h.store.trashContext())
      XCTAssertEqual(h.store.trashPurges.state(for: reopened), .running)
      XCTAssertThrowsError(try Self.start(h, context: reopened))
      await gate.release(Self.ack(h))
      await task.value
      let cancelled = await gate.observedCancellation()
      XCTAssertTrue(cancelled)
      XCTAssertEqual(h.store.trashPurges.state(for: reopened), .uncertain)
      XCTAssertThrowsError(try Self.start(h, context: reopened))
      try await Self.refresh(h, context: reopened)
      XCTAssertEqual(h.store.trashPurges.state(for: reopened), .ready)
      await (try Self.start(h, context: reopened)).value
      XCTAssertEqual(h.store.trashPurges.state(for: reopened), .confirmed)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
    }

    func testReadStartedBeforeMutationCannotClearItsTerminalRefreshBarrier() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let inventory = TrashTestGate<TrashListing>()
      let read = Task {
        try await h.store.checkedTrashInventory(
          context: context, authorization: { .bearer("synthetic") },
          inventory: { _ in await inventory.value() })
      }
      try await trashWait { await inventory.hasEntered() }
      await (try Self.start(h, context: context)).value
      XCTAssertEqual(h.store.trashPurges.state(for: context), .confirmed)
      await inventory.release(h.listing())
      do {
        _ = try await read.value
        XCTFail("An earlier read cleared a later write")
      } catch {
        XCTAssertTrue(error is AccountTrashPurgeError)
      }
      XCTAssertEqual(h.store.trashPurges.state(for: context), .confirmed)
      try await Self.refresh(h, context: context)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
    }

    func testForeignOrFailedRefreshCannotClearUncertaintyOrAdmitAnotherPurge() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let task = try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: context,
        authorization: { .bearer("synthetic") },
        purge: { _ in throw TrashPurgeError.outcomeUncertain })
      await task.value
      let foreign = h.listing(accountID: "foreign")
      do {
        _ = try await h.store.checkedTrashInventory(
          context: context, authorization: { .bearer("synthetic") }, inventory: { _ in foreign })
        XCTFail("Foreign read cleared a purge barrier")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      do {
        _ = try await h.store.checkedTrashInventory(
          context: context, authorization: { .bearer("synthetic") },
          inventory: { _ in throw CloudError.network })
        XCTFail("Failed read cleared a purge barrier")
      } catch { XCTAssertEqual(error as? CloudError, .network) }
      XCTAssertEqual(h.store.trashPurges.state(for: context), .uncertain)
      XCTAssertThrowsError(try Self.start(h, context: context))
    }

    func testSynchronousObserverCancellationBeforeTaskStartsNeverAcquiresCredentials() async throws
    {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let observation = h.store.trashPurges.$revision.dropFirst().sink { _ in
        h.store.trashPurges.cancel(context: context)
      }
      let acknowledgement = Self.ack(h)
      let task = try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: context,
        authorization: {
          XCTFail("Cancelled first turn acquired credentials")
          return .bearer("synthetic")
        },
        purge: { _ in
          XCTFail("Cancelled first turn dispatched purge")
          return acknowledgement
        })
      await task.value
      observation.cancel()
      XCTAssertEqual(h.store.trashPurges.state(for: context), .stopped)
    }

    func testStaleSheetCancellationCannotCancelNewExplicitAttempt() async throws {
      let h = TrashTestHarness()
      let old = try XCTUnwrap(h.store.trashContext())
      await (try Self.start(h, context: old)).value
      try await Self.refresh(h, context: old)
      let current = try XCTUnwrap(h.store.trashContext())
      let gate = TrashTestGate<AccessCredential>()
      let acknowledgement = Self.ack(h)
      let task = try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: current,
        authorization: { await gate.value() }, purge: { _ in acknowledgement })
      try await trashWait { await gate.hasEntered() }
      h.store.trashPurges.cancel(context: old)
      await gate.release(.bearer("synthetic"))
      await task.value
      XCTAssertEqual(h.store.trashPurges.state(for: current), .confirmed)
    }

    func testAdmittedServiceUsesRealCoreFreshInventoryAndExactDeleteBeforeReconciliation()
      async throws
    {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let graph = try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": h.space.id, "name": h.space.name,
            "root": ["id": h.space.rootItemID, "webDavUrl": h.space.davRoot.absoluteString],
          ]
        ]
      ])
      let xml = Data(
        """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/spaces/trash-bin/storage/deleted</d:href><d:propstat><d:prop><d:resourcetype/><oc:trashbin-original-filename>Report.txt</oc:trashbin-original-filename></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
        """.utf8)
      let transport = TrashTestTransport([
        HTTPResponse(status: 200, body: graph), HTTPResponse(status: 207, body: xml),
        HTTPResponse(status: 204, body: Data()),
      ])
      let client = TrashPurgeClient(
        account: CloudAccount(id: h.account.id, server: h.account.server, displayName: "Synthetic"),
        metadataTransport: transport, actionTransport: transport)
      let entry = h.entry()
      let listing = h.listing(entries: [entry])
      let task = try h.store.checkedTrashPurge(
        entry, listing: listing, context: context, authorization: { .bearer("synthetic") },
        purge: { try await client.permanentlyDelete(entry, from: listing, credential: $0) })
      await task.value
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "DELETE"])
      XCTAssertEqual(requests.last?.url?.path, "/dav/spaces/trash-bin/storage/deleted")
      XCTAssertEqual(h.store.trashPurges.state(for: context), .confirmed)
      XCTAssertThrowsError(try Self.start(h, context: context))
    }

    func testWrongAcknowledgementCannotConfirmOrReleaseTheRefreshBarrier() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let wrong = TrashPurgeAcknowledgement(
        accountID: h.account.id, spaceID: h.space.id, entryID: "another-item")
      let task = try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: context,
        authorization: { .bearer("synthetic") }, purge: { _ in wrong })
      await task.value
      XCTAssertEqual(h.store.trashPurges.state(for: context), .uncertain)
      XCTAssertThrowsError(try Self.start(h, context: context))
    }

    func testBatchChecksEachExactItemInOrderAndExcludesNewAndUnselectedRows() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let first = h.entry(id: "first")
      let second = h.entry(id: "second")
      let unselected = h.entry(id: "unselected")
      let new = h.entry(id: "new")
      let graph = try Self.graph(h)
      let deleted = HTTPResponse(status: 204, body: Data())
      let transport = TrashTestTransport([
        graph, Self.trash([first, second, unselected, new]), deleted,
        graph, Self.trash([second, unselected, new]), deleted,
      ])
      let task = try Self.startBatch(
        h, context: context, selected: [first, second],
        captured: [first, second, unselected], transport: transport)
      await task.value

      let requests = await transport.recorded()
      XCTAssertEqual(
        requests.map(\.httpMethod),
        [
          "GET", "PROPFIND", "DELETE", "GET", "PROPFIND", "DELETE",
        ])
      XCTAssertEqual(
        requests.filter { $0.httpMethod == "DELETE" }.map { $0.url?.path },
        [
          "/dav/spaces/trash-bin/storage/first", "/dav/spaces/trash-bin/storage/second",
        ])
      XCTAssertEqual(h.store.trashPurges.state(for: context), .confirmed)
      XCTAssertThrowsError(try Self.start(h, context: context)) {
        XCTAssertEqual(
          $0.localizedDescription, AccountTrashPurgeError.refreshRequired.localizedDescription)
      }
      try await Self.refresh(h, context: context)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
    }

    func testBatchStopsOnStaleOrUncertainSecondItemAndRetainsPartialBarrier() async throws {
      for stale in [true, false] {
        let h = TrashTestHarness()
        let context = try XCTUnwrap(h.store.trashContext())
        let first = h.entry(id: "first")
        let second = h.entry(id: "second")
        let third = h.entry(id: "third")
        let entries = [first, second, third]
        let graph = try Self.graph(h)
        var responses = [
          graph, Self.trash(entries), HTTPResponse(status: 204, body: Data()),
          graph, Self.trash(stale ? [third] : [second, third]),
        ]
        if !stale { responses.append(HTTPResponse(status: 500, body: Data())) }
        let transport = TrashTestTransport(responses)

        let task = try Self.startBatch(
          h, context: context, selected: entries, captured: entries, transport: transport)
        await task.value

        let requests = await transport.recorded()
        let deletePaths = requests.filter { $0.httpMethod == "DELETE" }.map { $0.url?.path }
        XCTAssertEqual(
          deletePaths,
          stale
            ? ["/dav/spaces/trash-bin/storage/first"]
            : ["/dav/spaces/trash-bin/storage/first", "/dav/spaces/trash-bin/storage/second"])
        XCTAssertEqual(requests.count, stale ? 5 : 6)
        XCTAssertEqual(h.store.trashPurges.state(for: context), .partial(confirmed: 1, selected: 3))
        XCTAssertThrowsError(try Self.start(h, context: context))
        try await Self.refresh(h, context: context)
        XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
      }
    }

    func testBatchCancellationRetainsRealTaskAndNeverBeginsUnattemptedItem() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let entries = [h.entry(id: "first"), h.entry(id: "second"), h.entry(id: "third")]
      let gate = TrashTestGate<TrashPurgeAcknowledgement>()
      let task = try h.store.checkedTrashPurge(
        entries, listing: h.listing(entries: entries), context: context,
        authorization: { .bearer("synthetic") },
        purge: { entry, _ in
          let ack = TrashPurgeAcknowledgement(
            accountID: entry.accountID, spaceID: entry.spaceID, entryID: entry.id)
          switch entry.id {
          case "first": return ack
          case "second": return await gate.value()
          default:
            XCTFail("Cancellation dispatched an unattempted batch item")
            return ack
          }
        })

      try await trashWait { await gate.hasEntered() }
      h.store.trashPurges.cancel(context: context)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .running)
      XCTAssertThrowsError(try h.store.trashPurges.beginRead(context))
      await gate.release(
        TrashPurgeAcknowledgement(accountID: h.account.id, spaceID: h.space.id, entryID: "second"))
      await task.value

      let cancelled = await gate.observedCancellation()
      XCTAssertTrue(cancelled)
      XCTAssertEqual(h.store.trashPurges.state(for: context), .partial(confirmed: 1, selected: 3))
      XCTAssertThrowsError(try Self.start(h, context: context))
    }

    func testBatchRejectsEmptyOversizedDuplicateForeignOrModifiedSelectionBeforeAuthorization()
      throws
    {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let first = h.entry(id: "café")
      let distinct = h.entry(id: "cafe\u{301}")
      let listing = h.listing(entries: [first, distinct])
      let oversized = (0...TrashPurgeCoordinator.maximumBatchItems).map {
        h.entry(id: "entry-\($0)")
      }
      let invalid: [[TrashEntry]] = [
        [], oversized, [first, first], [first, h.entry(accountID: "foreign")],
        [first, h.entry(id: distinct.id, name: "Changed.txt")], [first, h.entry(id: "missing")],
      ]
      for selected in invalid {
        XCTAssertThrowsError(
          try h.store.checkedTrashPurge(
            selected, listing: listing, context: context,
            authorization: {
              XCTFail("Invalid batch acquired credentials")
              return .bearer("synthetic")
            },
            purge: { entry, _ in
              XCTFail("Invalid batch dispatched a purge")
              return TrashPurgeAcknowledgement(
                accountID: entry.accountID, spaceID: entry.spaceID, entryID: entry.id)
            }))
        XCTAssertEqual(h.store.trashPurges.state(for: context), .ready)
      }
    }

    func testCanonicallyEquivalentIDsRemainByteDistinctInBatch() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let first = h.entry(id: "café")
      let distinct = h.entry(id: "cafe\u{301}")
      let graph = try Self.graph(h)
      let deleted = HTTPResponse(status: 204, body: Data())
      let transport = TrashTestTransport([
        graph, Self.trash([first, distinct]), deleted, graph, Self.trash([distinct]), deleted,
      ])
      let task = try Self.startBatch(
        h, context: context, selected: [first, distinct], captured: [first, distinct],
        transport: transport)
      await task.value
      let requests = await transport.recorded()
      let names = requests.filter { $0.httpMethod == "DELETE" }.map {
        Data(($0.url?.lastPathComponent ?? "").utf8)
      }
      XCTAssertEqual(names, [Data(first.id.utf8), Data(distinct.id.utf8)])
      XCTAssertEqual(h.store.trashPurges.state(for: context), .confirmed)
    }

    private static func startBatch(
      _ h: TrashTestHarness, context: TrashContext, selected: [TrashEntry], captured: [TrashEntry],
      transport: TrashTestTransport
    ) throws -> Task<Void, Never> {
      let listing = h.listing(entries: captured)
      let client = TrashPurgeClient(
        account: CloudAccount(id: h.account.id, server: h.account.server, displayName: "Synthetic"),
        metadataTransport: transport, actionTransport: transport)
      return try h.store.checkedTrashPurge(
        selected, listing: listing, context: context, authorization: { .bearer("synthetic") },
        purge: { entry, credential in
          try await client.permanentlyDelete(entry, from: listing, credential: credential)
        })
    }

    private static func graph(_ h: TrashTestHarness) throws -> HTTPResponse {
      let payload = try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": h.space.id, "name": h.space.name,
            "root": ["id": h.space.rootItemID, "webDavUrl": h.space.davRoot.absoluteString],
          ]
        ]
      ])
      return HTTPResponse(status: 200, body: payload)
    }

    private static func trash(_ entries: [TrashEntry]) -> HTTPResponse {
      let rows = entries.map { entry in
        let path = URL(string: "https://cloud.example.invalid/dav/spaces/trash-bin/storage")!
          .appendingPathComponent(entry.id).absoluteString
        return """
          <d:response><d:href>\(path)</d:href><d:propstat><d:prop><d:resourcetype/>
          <oc:trashbin-original-filename>\(entry.name)</oc:trashbin-original-filename>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          """
      }.joined()
      return HTTPResponse(
        status: 207,
        body: Data(
          """
          <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          \(rows)</d:multistatus>
          """.utf8))
    }

    private static func ack(_ h: TrashTestHarness) -> TrashPurgeAcknowledgement {
      TrashPurgeAcknowledgement(accountID: h.account.id, spaceID: h.space.id, entryID: h.entry().id)
    }

    private static func start(_ h: TrashTestHarness, context: TrashContext) throws -> Task<
      Void, Never
    > {
      let acknowledgement = ack(h)
      return try h.store.checkedTrashPurge(
        h.entry(), listing: h.listing(entries: [h.entry()]), context: context,
        authorization: { .bearer("synthetic") }, purge: { _ in acknowledgement })
    }

    private static func refresh(_ h: TrashTestHarness, context: TrashContext) async throws {
      let listing = h.listing()
      _ = try await h.store.checkedTrashInventory(
        context: context, authorization: { .bearer("synthetic") }, inventory: { _ in listing })
    }
  }
#endif
