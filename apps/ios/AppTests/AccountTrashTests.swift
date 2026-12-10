#if DEBUG
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountTrashTests: XCTestCase {
    func testSampleRefusesBeforeAuthorizationOrInventoryAndPreservesBrowser() async throws {
      let h = TrashTestHarness()
      h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: true)
      let context = try XCTUnwrap(h.store.trashContext())
      var authorized = false
      let gate = TrashTestGate<TrashListing>()
      let listing = h.listing()
      do {
        _ = try await h.store.checkedTrashInventory(
          context: context,
          authorization: {
            authorized = true
            return .bearer("synthetic")
          },
          inventory: { _ in await gate.immediateResult(listing) })
        XCTFail("Sample data must not acquire credentials or send requests")
      } catch { XCTAssertEqual(error as? AccountTrashError, .sampleAccount) }
      XCTAssertThrowsError(try h.store.trashServices(context: context)) {
        XCTAssertEqual($0 as? AccountTrashError, .sampleAccount)
      }
      XCTAssertFalse(authorized)
      let entered = await gate.hasEntered()
      XCTAssertFalse(entered)
      XCTAssertEqual(h.store.selectedSpace, h.space)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
      XCTAssertNil(AppStore().trashContext())
    }

    func testExactAccountAndSpaceBytesRejectCanonicalAliasesAndReplacedRoot() throws {
      let h = TrashTestHarness()
      let account = SavedAccount(
        id: "caf\u{e9}", server: h.account.server, username: "fixture", displayName: "Sample")
      h.store.adoptUITest(account: account, space: h.space, items: [], sampleMode: false)
      let captured = try XCTUnwrap(h.store.trashContext())
      let alias = SavedAccount(
        id: "cafe\u{301}", server: account.server, username: account.username,
        displayName: account.displayName)
      XCTAssertEqual(account, alias)
      h.store.adoptUITest(account: alias, space: h.space, items: [], sampleMode: false)
      XCTAssertFalse(h.store.trashContextIsCurrent(captured))
      let unicodeSpace = CloudSpace(
        id: "caf\u{e9}", name: "Personal", davRoot: h.space.davRoot, rootItemID: "root")
      h.store.adoptUITest(account: h.account, space: unicodeSpace, items: [], sampleMode: false)
      let spaceContext = try XCTUnwrap(h.store.trashContext())
      for replacement in [
        CloudSpace(
          id: "cafe\u{301}", name: unicodeSpace.name, davRoot: unicodeSpace.davRoot,
          rootItemID: unicodeSpace.rootItemID),
        CloudSpace(
          id: unicodeSpace.id, name: unicodeSpace.name, davRoot: unicodeSpace.davRoot,
          rootItemID: "replacement"),
        CloudSpace(
          id: unicodeSpace.id, name: unicodeSpace.name,
          davRoot: h.account.server.appendingPathComponent("dav/spaces/other"),
          rootItemID: unicodeSpace.rootItemID),
      ] {
        h.store.adoptUITest(account: h.account, space: replacement, items: [], sampleMode: false)
        XCTAssertFalse(h.store.trashContextIsCurrent(spaceContext))
      }
    }

    func testAuthorizationAwaitCannotCrossAccountOrNavigationChange() async throws {
      for change in ["account", "navigation", "cancellation"] {
        let h = TrashTestHarness()
        let context = try XCTUnwrap(h.store.trashContext())
        let authorization = TrashTestGate<AccessCredential>()
        let inventory = TrashTestGate<TrashListing>()
        let task = Task {
          try await h.store.checkedTrashInventory(
            context: context, authorization: { await authorization.value() },
            inventory: { _ in await inventory.value() })
        }
        try await trashWait { await authorization.hasEntered() }
        if change == "navigation" {
          await h.store.goBack()
        } else if change == "cancellation" {
          task.cancel()
        } else {
          h.store.adoptUITest(account: h.otherAccount, space: h.space, items: [], sampleMode: false)
        }
        await authorization.release(.bearer("synthetic-only"))
        do {
          _ = try await task.value
          XCTFail("A changed context must stop before inventory")
        } catch {
          if change == "cancellation" {
            XCTAssertTrue(error is CancellationError)
          } else {
            XCTAssertEqual(error as? AccountTrashError, .unavailable)
          }
        }
        let entered = await inventory.hasEntered()
        XCTAssertFalse(entered)
      }
    }

    func testLoadingWithoutGenerationChangeRejectsBeforeAndAfterAwaitBoundaries() async throws {
      for stage in ["before-authorization", "during-authorization", "during-inventory"] {
        let h = TrashTestHarness()
        let context = try XCTUnwrap(h.store.trashContext())
        let generation = h.store.contextGeneration
        let authorization = TrashTestGate<AccessCredential>()
        let inventory = TrashTestGate<TrashListing>()
        let listing = h.listing(entries: [h.entry()])
        var authorized = false
        if stage == "before-authorization" {
          try h.store.beginRelocation(generation: generation)
        }
        let task = Task {
          try await h.store.checkedTrashInventory(
            context: context,
            authorization: {
              authorized = true
              if stage == "during-authorization" { return await authorization.value() }
              return .bearer("synthetic-only")
            },
            inventory: { _ in
              if stage == "during-inventory" { return await inventory.value() }
              return await inventory.immediateResult(listing)
            })
        }
        if stage == "during-authorization" {
          try await trashWait { await authorization.hasEntered() }
          try h.store.beginRelocation(generation: generation)
          await authorization.release(.bearer("synthetic-only"))
        } else if stage == "during-inventory" {
          try await trashWait { await inventory.hasEntered() }
          try h.store.beginRelocation(generation: generation)
          await inventory.release(listing)
        }
        XCTAssertEqual(h.store.contextGeneration, generation)
        XCTAssertTrue(h.store.loading)
        XCTAssertFalse(h.store.trashContextIsCurrent(context))
        XCTAssertNil(h.store.trashContext())
        do {
          _ = try await task.value
          XCTFail("Browser work must block inventory admission and publication")
        } catch { XCTAssertEqual(error as? AccountTrashError, .unavailable) }
        XCTAssertEqual(authorized, stage != "before-authorization")
        let inventoryEntered = await inventory.hasEntered()
        XCTAssertEqual(inventoryEntered, stage == "during-inventory")
        XCTAssertEqual(h.store.selectedSpace, h.space)
        h.store.endRelocation(generation: generation)
        XCTAssertTrue(h.store.trashContextIsCurrent(context))
      }
    }

    func testPreCancelledLoadNeverAcquiresAuthorization() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      var authorized = false
      let listing = h.listing()
      let task = Task {
        try await h.store.checkedTrashInventory(
          context: context,
          authorization: {
            authorized = true
            return .bearer("synthetic")
          },
          inventory: { _ in listing })
      }
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled load accepted")
      } catch is CancellationError {}
      XCTAssertFalse(authorized)
    }

    func testRegisteredRequestIsCancelledByAccountSelectionAndLateResultIsRefused() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let gate = TrashTestGate<TrashListing>()
      let task = Task {
        try await h.store.checkedTrashInventory(
          context: context, authorization: { .bearer("synthetic") },
          inventory: { _ in await gate.value() })
      }
      try await trashWait { await gate.hasEntered() }
      // Stay disconnected: selectAccount still cancels the real request registry,
      // while sample mode refuses its follow-up Spaces refresh before credentials.
      h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: true)
      await h.store.selectAccount(h.account)
      await gate.release(h.listing())
      do {
        _ = try await task.value
        XCTFail("Late inventory accepted")
      } catch {
        XCTAssertTrue(error is CancellationError || error is AccountTrashError)
      }
      let cancelled = await gate.observedCancellation()
      XCTAssertTrue(cancelled)
      XCTAssertNil(h.store.selectedSpace)
      XCTAssertTrue(h.store.items.isEmpty)
    }

    func testLateInventoryCannotCrossSpaceChangeEvenWithoutCooperativeCancellation() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let gate = TrashTestGate<TrashListing>()
      let task = Task {
        try await h.store.checkedTrashInventory(
          context: context, authorization: { .bearer("synthetic") },
          inventory: { _ in await gate.value() })
      }
      try await trashWait { await gate.hasEntered() }
      h.store.adoptUITest(account: h.account, space: h.otherSpace, items: [], sampleMode: false)
      await gate.release(h.listing(entries: [h.entry()]))
      do {
        _ = try await task.value
        XCTFail("Late old-Space inventory accepted")
      } catch { XCTAssertEqual(error as? AccountTrashError, .unavailable) }
      XCTAssertEqual(h.store.selectedSpace, h.otherSpace)
      XCTAssertTrue(h.store.items.isEmpty)
    }

    func testWrongAccountSpaceAndEntryScopeAreRejectedWithoutBrowserChanges() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      for listing in [
        h.listing(accountID: "other"), h.listing(space: h.otherSpace),
        h.listing(entries: [h.entry(accountID: "other")]),
        h.listing(entries: [h.entry(spaceID: "other")]),
      ] {
        do {
          _ = try await h.store.checkedTrashInventory(
            context: context, authorization: { .bearer("synthetic") }, inventory: { _ in listing })
          XCTFail("Foreign inventory accepted")
        } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      }
      XCTAssertEqual(h.store.selectedAccount, h.account)
      XCTAssertEqual(h.store.selectedSpace, h.space)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
    }

    func testAdmittedBoundaryUsesFreshGraphThenPropfindAndRetainsUnknownMetadata() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let graph = try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": h.space.id, "name": "Fresh name",
            "root": ["id": h.space.rootItemID, "webDavUrl": h.space.davRoot.absoluteString],
          ]
        ]
      ])
      let xml = Data(
        """
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/spaces/trash-bin/storage/deleted</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
        """.utf8)
      let transport = TrashTestTransport([
        HTTPResponse(status: 200, body: graph), HTTPResponse(status: 207, body: xml),
      ])
      let client = TrashClient(
        account: CloudAccount(id: h.account.id, server: h.account.server, displayName: "Sample"),
        transport: transport)
      let space = h.space
      let result = try await h.store.checkedTrashInventory(
        context: context, authorization: { .bearer("synthetic-only") },
        inventory: { try await client.inventory(in: space, credential: $0) })
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
      XCTAssertEqual(
        requests.map { $0.url?.path },
        [
          "/graph/v1.0/me/drives", "/dav/spaces/trash-bin/storage",
        ])
      XCTAssertEqual(result.space.name, "Fresh name")
      XCTAssertEqual(result.entries.count, 1)
      XCTAssertEqual(result.entries[0].encryption, .unknown)
      XCTAssertNil(result.entries[0].size)
      XCTAssertNil(result.entries[0].deletedAt)
    }
  }

  @MainActor
  struct TrashTestHarness {
    let store = AppStore()
    let account = SavedAccount(
      id: "trash-fixture", server: URL(string: "https://cloud.example.invalid")!,
      username: "fixture", displayName: "Sample")
    var otherAccount: SavedAccount {
      SavedAccount(id: "other", server: account.server, username: "other", displayName: "Other")
    }
    var space: CloudSpace {
      CloudSpace(
        id: "drive", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/storage"),
        rootItemID: "root")
    }
    var otherSpace: CloudSpace {
      CloudSpace(id: "other", name: "Other", davRoot: space.davRoot, rootItemID: "other-root")
    }
    init() { store.adoptUITest(account: account, space: space, items: [], sampleMode: false) }
    func listing(
      accountID: String? = nil, space: CloudSpace? = nil, entries: [TrashEntry] = []
    ) -> TrashListing {
      TrashListing(accountID: accountID ?? account.id, space: space ?? self.space, entries: entries)
    }
    func entry(
      accountID: String? = nil, spaceID: String? = nil, id: String = "deleted",
      name: String = "Report.txt"
    ) -> TrashEntry {
      TrashEntry(
        accountID: accountID ?? account.id, spaceID: spaceID ?? space.id, id: id,
        name: name, originalPath: nil, isFolder: false, deletedAt: nil, size: nil,
        encryption: .unknown)
    }
  }

  actor TrashTestGate<Value: Sendable> {
    private var entered = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Value, Never>?
    func value() async -> Value {
      entered = true
      let result = await withCheckedContinuation { continuation = $0 }
      cancelled = Task.isCancelled
      return result
    }
    func immediateResult(_ value: Value) -> Value {
      entered = true
      return value
    }
    func hasEntered() -> Bool { entered }
    func observedCancellation() -> Bool { cancelled }
    func release(_ value: Value) {
      continuation?.resume(returning: value)
      continuation = nil
    }
  }

  actor TrashTestTransport: HTTPTransport {
    private var responses: [HTTPResponse]
    private var requests: [URLRequest] = []
    init(_ responses: [HTTPResponse]) { self.responses = responses }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      requests.append(request)
      guard !responses.isEmpty else { throw CloudError.network }
      return responses.removeFirst()
    }
    func recorded() -> [URLRequest] { requests }
  }

  @MainActor
  func trashWait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
      guard ContinuousClock.now < deadline else { throw TrashTestWaitError.timeout }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  enum TrashTestWaitError: Error { case timeout }
#endif
