#if DEBUG
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountFileVersionsTests: XCTestCase {
    func testSampleRefusesBeforeAuthorizationOrNetworkAndPreservesBrowser() async throws {
      let h = FileVersionsTestHarness()
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: true)
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      var authorized = false
      let gate = FileVersionsTestGate<FileVersionListing>()
      let listing = h.listing()
      do {
        _ = try await h.store.checkedFileVersions(
          context: context,
          authorization: {
            authorized = true
            return .bearer("synthetic")
          }, list: { _ in await gate.immediate(listing) })
        XCTFail("Sample files must not acquire credentials or request history")
      } catch { XCTAssertEqual(error as? AccountFileVersionsError, .sampleAccount) }
      XCTAssertThrowsError(try h.store.fileVersionsServices(context: context)) {
        XCTAssertEqual($0 as? AccountFileVersionsError, .sampleAccount)
      }
      XCTAssertFalse(authorized)
      let entered = await gate.hasEntered()
      XCTAssertFalse(entered)
      XCTAssertEqual(h.store.items, [h.item])
      XCTAssertEqual(h.store.folder, h.space.davRoot)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
      XCTAssertNil(AppStore().fileVersionsContext(for: h.item))
    }

    func testOnlyCurrentOrdinaryStrongVersionSourcesCanBeCaptured() {
      let h = FileVersionsTestHarness()
      for item in [
        h.file(folder: true), h.file(encrypted: true), h.file(etag: nil),
        h.file(etag: "W/\"weak\""), h.file(etag: "unquoted"), h.file(etag: "\"line\nfeed\""),
        h.file(size: nil), h.file(size: -1),
        h.file(url: h.account.server.appendingPathComponent("elsewhere/Report.txt")),
      ] {
        h.store.adoptUITest(account: h.account, space: h.space, items: [item], sampleMode: false)
        XCTAssertNil(h.store.fileVersionsContext(for: item))
      }
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: false)
      XCTAssertNil(h.store.fileVersionsContext(for: h.file(id: "other")))
    }

    func testExactAccountSpaceAndCompleteItemBytesInvalidateCapturedSource() throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let alias = SavedAccount(
        id: "cafe\u{301}", server: h.account.server, username: h.account.username,
        displayName: h.account.displayName)
      XCTAssertEqual(alias, h.account)
      h.store.adoptUITest(account: alias, space: h.space, items: [h.item], sampleMode: false)
      XCTAssertFalse(h.store.fileVersionsContextIsCurrent(context))
      for space in [
        CloudSpace(id: h.space.id, name: h.space.name, davRoot: h.space.davRoot, rootItemID: "new"),
        CloudSpace(
          id: h.space.id, name: h.space.name,
          davRoot: h.account.server.appendingPathComponent("dav/spaces/replaced"),
          rootItemID: "root"),
      ] {
        h.store.adoptUITest(account: h.account, space: space, items: [h.item], sampleMode: false)
        XCTAssertFalse(h.store.fileVersionsContextIsCurrent(context))
      }
      let unicodeSpace = CloudSpace(
        id: "caf\u{e9}", name: h.space.name, davRoot: h.space.davRoot,
        rootItemID: h.space.rootItemID)
      h.store.adoptUITest(
        account: h.account, space: unicodeSpace, items: [h.item], sampleMode: false)
      let spaceContext = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let spaceAlias = CloudSpace(
        id: "cafe\u{301}", name: unicodeSpace.name, davRoot: unicodeSpace.davRoot,
        rootItemID: unicodeSpace.rootItemID)
      XCTAssertEqual(unicodeSpace, spaceAlias)
      h.store.adoptUITest(account: h.account, space: spaceAlias, items: [h.item], sampleMode: false)
      XCTAssertFalse(h.store.fileVersionsContextIsCurrent(spaceContext))
      let source = h.file(id: "caf\u{e9}", etag: "\"caf\u{e9}\"")
      h.store.adoptUITest(account: h.account, space: h.space, items: [source], sampleMode: false)
      let captured = try XCTUnwrap(h.store.fileVersionsContext(for: source))
      for changed in [
        h.file(id: "cafe\u{301}", etag: source.etag),
        h.file(id: source.id, etag: "\"cafe\u{301}\""),
        h.file(id: source.id, etag: source.etag, size: 43),
        h.file(id: source.id, etag: source.etag, permissions: "changed"),
        h.file(id: source.id, etag: source.etag, modifiedAt: Date(timeIntervalSince1970: 20)),
      ] {
        h.store.adoptUITest(account: h.account, space: h.space, items: [changed], sampleMode: false)
        XCTAssertFalse(h.store.fileVersionsContextIsCurrent(captured))
      }
    }

    func testAuthorizationCannotCrossAccountFolderVersionLoadingOrCancellation() async throws {
      for change in ["account", "folder", "version", "loading", "cancel"] {
        let h = FileVersionsTestHarness()
        let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
        let authorization = FileVersionsTestGate<AccessCredential>()
        let network = FileVersionsTestGate<FileVersionListing>()
        let listing = h.listing()
        let work = Task {
          try await h.store.checkedFileVersions(
            context: context, authorization: { await authorization.value() },
            list: { _ in await network.immediate(listing) })
        }
        try await fileVersionsWait { await authorization.hasEntered() }
        switch change {
        case "folder": await h.store.goBack()
        case "version":
          h.store.publishRelocationItems(
            [h.file(etag: "\"new\"")], generation: h.store.contextGeneration)
        case "loading": try h.store.beginRelocation(generation: h.store.contextGeneration)
        case "cancel": work.cancel()
        default:
          h.store.adoptUITest(account: h.otherAccount, space: h.space, items: [], sampleMode: false)
        }
        await authorization.release(.bearer("synthetic"))
        do {
          _ = try await work.value
          XCTFail("Changed source must not reach history transport")
        } catch {
          if change == "cancel" {
            XCTAssertTrue(error is CancellationError)
          } else {
            XCTAssertEqual(error as? AccountFileVersionsError, .unavailable)
          }
        }
        let entered = await network.hasEntered()
        XCTAssertFalse(entered)
      }
    }

    func testPreCancelledAndAlreadyLoadingRequestsNeverAuthorize() async throws {
      for mode in ["cancel", "loading"] {
        let h = FileVersionsTestHarness()
        let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
        let listing = h.listing()
        var authorized = false
        if mode == "loading" { try h.store.beginRelocation(generation: h.store.contextGeneration) }
        let work = Task {
          try await h.store.checkedFileVersions(
            context: context,
            authorization: {
              authorized = true
              return .bearer("synthetic")
            }, list: { _ in listing })
        }
        if mode == "cancel" { work.cancel() }
        do {
          _ = try await work.value
          XCTFail("Unavailable requests must stop before credentials")
        } catch {
          if mode == "cancel" {
            XCTAssertTrue(error is CancellationError)
          } else {
            XCTAssertEqual(error as? AccountFileVersionsError, .unavailable)
          }
        }
        XCTAssertFalse(authorized)
      }
    }

    func testStaleAuthorizationErrorIsRefusedBeforeNetwork() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let gate = FileVersionsTestGate<Bool>()
      let network = FileVersionsTestGate<FileVersionListing>()
      let listing = h.listing()
      let work = Task {
        try await h.store.checkedFileVersions(
          context: context,
          authorization: {
            _ = await gate.value()
            throw CloudError.network
          }, list: { _ in await network.immediate(listing) })
      }
      try await fileVersionsWait { await gate.hasEntered() }
      h.store.publishRelocationItems(
        [h.file(etag: "\"new\"")], generation: h.store.contextGeneration)
      await gate.release(true)
      do {
        _ = try await work.value
        XCTFail("A stale credential error must not escape the captured-source boundary")
      } catch { XCTAssertEqual(error as? AccountFileVersionsError, .unavailable) }
      let entered = await network.hasEntered()
      XCTAssertFalse(entered)
    }

    func testRegisteredNetworkCancellationRejectsLateHistory() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let gate = FileVersionsTestGate<FileVersionListing>()
      let work = Task {
        try await h.store.checkedFileVersions(
          context: context, authorization: { .bearer("synthetic") },
          list: { _ in await gate.value() })
      }
      try await fileVersionsWait { await gate.hasEntered() }
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: true)
      await h.store.selectAccount(h.account)
      await gate.release(h.listing())
      do {
        _ = try await work.value
        XCTFail("Late history must not restore departed browser state")
      } catch {
        XCTAssertTrue(error is CancellationError || error is AccountFileVersionsError)
      }
      let cancelled = await gate.observedCancellation()
      XCTAssertTrue(cancelled)
      XCTAssertNil(h.store.selectedSpace)
      XCTAssertTrue(h.store.items.isEmpty)
    }

    func testLateHistoryAndErrorsCannotCrossSourceChanges() async throws {
      for fails in [false, true] {
        let h = FileVersionsTestHarness()
        let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
        let gate = FileVersionsTestGate<Bool>()
        let listing = h.listing()
        let work = Task {
          try await h.store.checkedFileVersions(
            context: context, authorization: { .bearer("synthetic") },
            list: { _ in
              _ = await gate.value()
              if fails { throw CloudError.network }
              return listing
            })
        }
        try await fileVersionsWait { await gate.hasEntered() }
        h.store.publishRelocationItems(
          [h.file(etag: "\"new\"")], generation: h.store.contextGeneration)
        await gate.release(true)
        do {
          _ = try await work.value
          XCTFail("A stale response or error must not cross version changes")
        } catch { XCTAssertEqual(error as? AccountFileVersionsError, .unavailable) }
      }
    }

    func testForeignAccountRootAndChangedSourceListingsAreRefused() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let replaced = CloudSpace(
        id: h.space.id, name: h.space.name, davRoot: h.space.davRoot, rootItemID: "replacement")
      for listing in [
        h.listing(accountID: "cafe\u{301}"), h.listing(space: replaced),
        h.listing(item: h.file(id: "other")), h.listing(item: h.file(etag: "\"changed\"")),
        h.listing(item: h.file(size: 43)), h.listing(item: h.file(encrypted: true)),
      ] {
        do {
          _ = try await h.store.checkedFileVersions(
            context: context, authorization: { .bearer("synthetic") }, list: { _ in listing })
          XCTFail("Foreign metadata must not be accepted")
        } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      }
      XCTAssertEqual(h.store.items, [h.item])
    }

    func testCurrentHistoryAcceptsFreshDisplayMetadataWithoutBrowserMutation() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let freshSpace = CloudSpace(
        id: h.space.id, name: "Fresh display name", davRoot: h.space.davRoot,
        rootItemID: h.space.rootItemID)
      let freshItem = h.file(permissions: "fresh", modifiedAt: Date(timeIntervalSince1970: 20))
      let listing = h.listing(
        space: freshSpace, item: freshItem,
        versions: [RemoteFileVersion(id: "revision", modifiedAt: nil, size: nil)])
      let result = try await h.store.checkedFileVersions(
        context: context, authorization: { .bearer("synthetic") }, list: { _ in listing })
      XCTAssertEqual(result.space.name, freshSpace.name)
      XCTAssertEqual(result.item.permissions, freshItem.permissions)
      XCTAssertEqual(result.versions.count, 1)
      XCTAssertNil(result.versions.first?.size)
      XCTAssertNil(result.versions.first?.modifiedAt)
      XCTAssertEqual(h.store.items, [h.item])
      XCTAssertEqual(h.store.selectedSpace, h.space)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
    }
  }

  @MainActor
  struct FileVersionsTestHarness {
    let store = AppStore()
    let account = SavedAccount(
      id: "caf\u{e9}", server: URL(string: "https://cloud.example.invalid")!,
      username: "fixture", displayName: "Sample")
    var otherAccount: SavedAccount {
      SavedAccount(id: "other", server: account.server, username: "other", displayName: "Other")
    }
    var space: CloudSpace {
      CloudSpace(
        id: "space", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/storage"),
        rootItemID: "root")
    }
    var item: CloudItem { file() }
    init() { store.adoptUITest(account: account, space: space, items: [item], sampleMode: false) }
    func file(
      id: String = "file", etag: String? = "\"version\"", size: Int64? = 42,
      folder: Bool = false, encrypted: Bool = false, url: URL? = nil,
      permissions: String? = "R", modifiedAt: Date? = nil
    ) -> CloudItem {
      CloudItem(
        id: id, name: "Report.txt", url: url ?? space.davRoot.appendingPathComponent("Report.txt"),
        isFolder: folder, size: size, modifiedAt: modifiedAt, etag: etag,
        permissions: permissions, isEncryptedBoundary: encrypted)
    }
    func listing(
      accountID: String? = nil, space: CloudSpace? = nil, item: CloudItem? = nil,
      versions: [RemoteFileVersion] = []
    ) -> FileVersionListing {
      FileVersionListing(
        accountID: accountID ?? account.id, space: space ?? self.space, item: item ?? self.item,
        versions: versions)
    }
  }

  actor FileVersionsTestGate<Value: Sendable> {
    private var entered = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Value, Never>?
    func value() async -> Value {
      entered = true
      let result = await withCheckedContinuation { continuation = $0 }
      cancelled = Task.isCancelled
      return result
    }
    func immediate(_ value: Value) -> Value {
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

  @MainActor
  func fileVersionsWait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
      guard ContinuousClock.now < deadline else { throw FileVersionsTestWaitError.timeout }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  enum FileVersionsTestWaitError: Error { case timeout }
#endif
