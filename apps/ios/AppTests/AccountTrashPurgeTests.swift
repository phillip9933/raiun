#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountTrashPurgeTests: XCTestCase {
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
