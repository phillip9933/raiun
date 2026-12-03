#if DEBUG
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class AccountGuestPermissionsTests: XCTestCase {
    func testSampleRefusesBeforeAuthorizationAndNetworkWithoutChangingFiles() async throws {
      let h = GuestPermissionsHarness(sample: true)
      let context = try h.context()
      let listing = try await h.listing()
      let effects = FavoritesEffects()
      do {
        _ = try await h.store.checkedGuestPermissions(
          context: context, authorization: { await effects.authorize() },
          list: { _ in
            _ = await effects.fetched()
            return listing
          })
        XCTFail("Sample accounts must not acquire credentials or request permissions")
      } catch { XCTAssertEqual(error as? AccountGuestPermissionsError, .sampleAccount) }
      do {
        _ = try await h.store.guestPermissionsServices(context: context).list()
        XCTFail("Production services must not fall back from sample data to network")
      } catch { XCTAssertEqual(error as? AccountGuestPermissionsError, .sampleAccount) }
      let authorized = await effects.authorizations
      let reads = await effects.snapshots
      XCTAssertEqual(authorized, 0)
      XCTAssertEqual(reads, 0)
      XCTAssertEqual(h.store.items, [h.data.item])
      XCTAssertEqual(h.store.folder, h.data.space.davRoot)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
    }

    func testOrdinaryFileAndFolderInventoryUseRealParserWithoutBrowserMutation() async throws {
      for folder in [false, true] {
        let h = GuestPermissionsHarness(folder: folder)
        let context = try h.context()
        let data = h.data
        let transport = GuestPermissionsHostTransport(data: data)
        let client = GuestPermissionsClient(
          account: data.cloud, transport: transport, permissionsTransport: transport)
        let result = try await h.store.checkedGuestPermissions(
          context: context, authorization: { .bearer("fixture-only") },
          list: { try await client.list(for: data.item, in: data.space, credential: $0) })
        XCTAssertTrue(context.accepts(result))
        XCTAssertEqual(result.guests.first?.email, "guest@example.test")
        XCTAssertEqual(result.item.isFolder, folder)
        let requests = await transport.recorded()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
        XCTAssertEqual(h.store.items, [data.item])
        XCTAssertEqual(h.store.selectedSpace, data.space)
        XCTAssertNil(h.store.message)
      }
    }

    func testOnlyFolderDirectChildAdmitsADAVCollectionTrailingSlash() throws {
      let h = GuestPermissionsHarness()
      let url = h.data.space.davRoot.appendingPathComponent("Team", isDirectory: true)
      for folder in [true, false] {
        let item = CloudItem(
          id: h.data.item.id, name: "Team", url: url, isFolder: folder,
          size: folder ? nil : 12, modifiedAt: nil, etag: nil)
        h.store.adoptUITest(
          account: h.data.account, space: h.data.space, items: [item], sampleMode: false)
        let sharing = try XCTUnwrap(h.store.sharingContext(for: item))
        let context = h.store.guestPermissionsContext(for: sharing)
        if folder {
          XCTAssertEqual(context?.sharing.item.url.absoluteString, url.absoluteString)
        } else {
          XCTAssertNil(context)
        }
      }
    }

    func testRootEncryptedForeignAndMalformedGraphTargetsCannotBeCaptured() throws {
      let h = GuestPermissionsHarness()
      let original = h.data.item
      let cases = [
        CloudItem(
          id: h.data.space.rootItemID, name: original.name, url: original.url, isFolder: false,
          size: 12, modifiedAt: nil, etag: nil),
        CloudItem(
          id: original.id, name: original.name, url: h.data.space.davRoot, isFolder: true,
          size: nil, modifiedAt: nil, etag: nil),
        CloudItem(
          id: "..", name: original.name, url: original.url, isFolder: false, size: 12,
          modifiedAt: nil, etag: nil),
        CloudItem(
          id: original.id, name: original.name, url: original.url, isFolder: false, size: 12,
          modifiedAt: nil, etag: nil, isEncryptedBoundary: true),
        CloudItem(
          id: original.id, name: original.name,
          url: URL(string: "https://foreign.invalid/Plan.txt")!, isFolder: false, size: 12,
          modifiedAt: nil, etag: nil),
      ]
      for item in cases {
        h.store.adoptUITest(
          account: h.data.account, space: h.data.space, items: [item], sampleMode: false)
        let sharing = ItemSharingContext(
          session: try XCTUnwrap(h.store.searchContext()), item: item, space: h.data.space)
        XCTAssertNil(h.store.guestPermissionsContext(for: sharing))
      }
    }

    func testCapturedIdentityRejectsUnicodeAccountAliasChangedSpaceAndCompleteItem() throws {
      let h = GuestPermissionsHarness()
      let account = SavedAccount(
        id: "caf\u{e9}", server: h.data.server, username: "fixture", displayName: "Sample")
      h.store.adoptUITest(
        account: account, space: h.data.space, items: [h.data.item], sampleMode: false)
      let context = try h.context()
      let alias = SavedAccount(
        id: "cafe\u{301}", server: account.server, username: account.username,
        displayName: account.displayName)
      XCTAssertEqual(account, alias)
      h.store.adoptUITest(
        account: alias, space: h.data.space, items: [h.data.item], sampleMode: false)
      XCTAssertFalse(h.store.guestPermissionsContextIsCurrent(context))
      h.store.adoptUITest(
        account: h.data.account, space: h.data.space, items: [h.data.item], sampleMode: false)
      let source = try h.context()
      let replacement = CloudSpace(
        id: h.data.space.id, name: h.data.space.name, davRoot: h.data.space.davRoot,
        rootItemID: "replacement")
      h.store.adoptUITest(
        account: h.data.account, space: replacement, items: [h.data.item], sampleMode: false)
      XCTAssertFalse(h.store.guestPermissionsContextIsCurrent(source))
      let old = h.data.item
      let changed = CloudItem(
        id: old.id, name: old.name, url: old.url, isFolder: old.isFolder, size: old.size,
        modifiedAt: old.modifiedAt, etag: old.etag, permissions: "changed")
      h.store.adoptUITest(
        account: h.data.account, space: h.data.space, items: [changed], sampleMode: false)
      XCTAssertFalse(h.store.guestPermissionsContextIsCurrent(source))
    }

    func testCredentialAwaitCannotCrossLoadingFolderAccountItemOrCancellation() async throws {
      for change in ["loading", "folder", "account", "item", "credential-error", "cancel"] {
        let h = GuestPermissionsHarness()
        let context = try h.context()
        let result = try await h.listing()
        let authorization = FileVersionsTestGate<AccessCredential>()
        let network = FileVersionsTestGate<GuestPermissionsListing>()
        let work = Task {
          try await h.store.checkedGuestPermissions(
            context: context,
            authorization: {
              let credential = await authorization.value()
              if change == "credential-error" { throw CloudError.network }
              return credential
            },
            list: { _ in await network.immediate(result) })
        }
        try await fileVersionsWait { await authorization.hasEntered() }
        switch change {
        case "loading": try h.store.beginRelocation(generation: h.store.contextGeneration)
        case "folder": await h.store.goBack()
        case "item", "credential-error":
          h.store.publishRelocationItems([], generation: h.store.contextGeneration)
        case "cancel": work.cancel()
        default:
          h.store.adoptUITest(
            account: SavedAccount(
              id: "other", server: h.data.server, username: "other", displayName: "Other"),
            space: h.data.space, items: [], sampleMode: false)
        }
        await authorization.release(.bearer("fixture-only"))
        do {
          _ = try await work.value
          XCTFail("Stale caller reached permissions transport")
        } catch {
          if change == "cancel" {
            XCTAssertTrue(error is CancellationError)
          } else {
            XCTAssertEqual(error as? AccountGuestPermissionsError, .unavailable)
          }
        }
        let entered = await network.hasEntered()
        XCTAssertFalse(entered)
      }
    }

    func testRegisteredNetworkCancellationAndLateErrorsCannotPublishAfterAccountSelection()
      async throws
    {
      for failure in [false, true] {
        let h = GuestPermissionsHarness()
        let context = try h.context()
        let result = try await h.listing()
        let gate = FileVersionsTestGate<Bool>()
        let work = Task {
          try await h.store.checkedGuestPermissions(
            context: context, authorization: { .bearer("fixture-only") },
            list: { _ in
              _ = await gate.value()
              if failure { throw CloudError.network }
              return result
            })
        }
        try await fileVersionsWait { await gate.hasEntered() }
        // Keep the test account offline before the real account-selection cancellation path.
        h.store.adoptUITest(
          account: h.data.account, space: h.data.space, items: [h.data.item], sampleMode: true)
        await h.store.selectAccount(h.data.account)
        await gate.release(true)
        do {
          _ = try await work.value
          XCTFail("Changed account session received old permissions or errors")
        } catch { XCTAssertEqual(error as? AccountGuestPermissionsError, .unavailable) }
        let cancelled = await gate.observedCancellation()
        XCTAssertTrue(cancelled)
        XCTAssertTrue(h.store.items.isEmpty)
      }
    }

    func testWrongServerAccountSpaceOrItemMetadataIsRejected() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let valid = try await h.listing()
      for result in [
        GuestPermissionsListing(
          accountID: "other", server: valid.server, space: valid.space, item: valid.item,
          guests: valid.guests, roles: valid.roles),
        GuestPermissionsListing(
          accountID: valid.accountID, server: URL(string: "https://foreign.invalid")!,
          space: valid.space, item: valid.item, guests: valid.guests, roles: valid.roles),
        GuestPermissionsListing(
          accountID: valid.accountID, server: valid.server,
          space: CloudSpace(
            id: "other", name: valid.space.name, davRoot: valid.space.davRoot,
            rootItemID: valid.space.rootItemID), item: valid.item, guests: valid.guests,
          roles: valid.roles),
        GuestPermissionsListing(
          accountID: valid.accountID, server: valid.server, space: valid.space,
          item: CloudItem(
            id: "other", name: valid.item.name, url: valid.item.url, isFolder: false, size: 12,
            modifiedAt: nil, etag: nil), guests: valid.guests, roles: valid.roles),
      ] {
        do {
          _ = try await h.store.checkedGuestPermissions(
            context: context, authorization: { .bearer("fixture-only") }, list: { _ in result })
          XCTFail("Foreign inventory metadata was accepted")
        } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      }
    }
  }
#endif
