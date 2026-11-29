#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class AccountFavoritesTests: XCTestCase {
    func testCompleteRefreshPublishesCheckedMembershipAndCompleteEmptyListEstablishesAbsence()
      async throws
    {
      let h = try FavoritesHarness(test: self)
      let data = h.data
      h.install(snapshot: { try await data.snapshot() })
      let context = try h.context()
      XCTAssertEqual(h.store.favorites.provenance, .unknown)
      await h.store.loadFavorites(context: context)
      XCTAssertEqual(h.store.favorites.provenance, .checked)
      XCTAssertEqual(
        h.store.favorites.membership(item: data.item, space: data.space, account: data.account),
        true)
      h.store.favorites.cancel()
      XCTAssertEqual(h.store.favorites.provenance, .checked)
      h.install(snapshot: { try await data.snapshot(empty: true) })
      await h.store.loadFavorites(context: context, savedFirst: false)
      XCTAssertEqual(h.store.favorites.listing?.rows.count, 0)
      XCTAssertEqual(
        h.store.favorites.membership(item: data.item, space: data.space, account: data.account),
        false)
    }

    func testPartialRefreshKeepsSavedListWithoutClaimingCurrentAbsence() async throws {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      _ = try await h.disk.write(snapshot, account: h.data.cloud)
      h.install(snapshot: { throw FavoriteInventoryError.incompleteResponse })
      await h.store.loadFavorites(context: try h.context())
      XCTAssertEqual(h.store.favorites.provenance, .saved)
      XCTAssertEqual(h.store.favorites.listing?.rows.count, 1)
      XCTAssertNil(
        h.store.favorites.membership(
          item: h.data.item, space: h.data.space, account: h.data.account))
      XCTAssertNotNil(h.store.favorites.failure)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertEqual(saved?.rows.count, 1)
    }

    func testSampleModeDeniesEvenInstalledTestServicesBeforeEffects() async throws {
      let h = try FavoritesHarness(test: self)
      let data = h.data
      h.install(snapshot: { try await data.snapshot() })
      h.store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: true)
      await h.store.loadFavorites(context: try h.context())
      let credentials = await h.effects.authorizations
      let snapshots = await h.effects.snapshots
      XCTAssertEqual(credentials, 0)
      XCTAssertEqual(snapshots, 0)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: h.root.appendingPathComponent("Favorites").path))
      XCTAssertEqual(h.store.favorites.provenance, .unknown)
      XCTAssertEqual(
        h.store.favorites.failure, AccountFavoritesError.sampleAccount.localizedDescription)
    }

    func testPreCancelledLoadCannotAcquireCredentialsOrCreateCache() async throws {
      let h = try FavoritesHarness(test: self)
      let data = h.data
      h.install(snapshot: { try await data.snapshot() })
      let context = try h.context()
      let task = Task { await h.store.loadFavorites(context: context) }
      task.cancel()
      await task.value
      let credentials = await h.effects.authorizations
      XCTAssertEqual(credentials, 0)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: h.root.appendingPathComponent("Favorites").path))
      XCTAssertFalse(h.store.favorites.busy)
    }

    func testLateRefreshAfterAccountChangeCannotPublishOrWriteCache() async throws {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      let gate = FavoritesGate<FavoriteSnapshot>()
      defer { Task { await gate.release(snapshot) } }
      h.install(snapshot: { await gate.value() })
      let context = try h.context()
      let task = Task { await h.store.loadFavorites(context: context, savedFirst: false) }
      try await gate.entered()
      let other = FavoritesHostData()
      h.store.adoptUITest(account: other.account, space: other.space, items: [])
      await gate.release(snapshot)
      await task.value
      XCTAssertNil(h.store.favorites.listing)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertNil(saved)
    }

    func testCancelledRefreshKeepsSavedListAndRejectsLateResultWithCurrentContext() async throws {
      let h = try FavoritesHarness(test: self)
      let empty = try await h.data.snapshot(empty: true)
      let snapshot = try await h.data.snapshot()
      _ = try await h.disk.write(empty, account: h.data.cloud)
      let gate = FavoritesGate<FavoriteSnapshot>()
      defer { Task { await gate.release(snapshot) } }
      h.install(snapshot: { await gate.value() })
      let context = try h.context()
      let task = Task { await h.store.loadFavorites(context: context) }
      try await gate.entered()
      h.store.favorites.cancel()
      await gate.release(snapshot)
      await task.value
      XCTAssertTrue(h.store.searchContextIsCurrent(context))
      XCTAssertEqual(h.store.favorites.provenance, .saved)
      XCTAssertEqual(h.store.favorites.listing?.rows.count, 0)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertEqual(saved?.rows.count, 0)
    }

    func testLateLocationAfterNavigationCannotRestoreDepartedFolder() async throws {
      let h = try FavoritesHarness(test: self)
      let data = h.data
      let snapshot = try await data.snapshot()
      let locator = try XCTUnwrap(snapshot.locators.first)
      let location = try await data.location(locator)
      let gate = FavoritesGate<SearchLocation>()
      defer { Task { await gate.release(location) } }
      h.install(snapshot: { snapshot }, resolve: { _ in await gate.value() })
      let context = try h.context()
      await h.store.loadFavorites(context: context)
      let task = Task { await h.store.showFavorite(locator, context: context) }
      try await gate.entered()
      await h.store.goBack()
      await gate.release(location)
      let located = await task.value
      XCTAssertFalse(located)
      XCTAssertNil(h.store.selectedSpace)
      XCTAssertTrue(h.store.items.isEmpty)
    }

    func testShowInFolderUsesAuthoritativeHydrationAndPreservesSearchInstallation() async throws {
      let h = try FavoritesHarness(test: self)
      let data = h.data
      await h.store.goBack()
      h.install(snapshot: { try await data.snapshot() })
      let context = try h.context()
      await h.store.loadFavorites(context: context)
      let locator = try XCTUnwrap(h.store.favorites.listing?.rows.first?.locator)
      let located = await h.store.showFavorite(locator, context: context)
      XCTAssertTrue(located)
      XCTAssertEqual(h.store.selectedSpace, data.space)
      XCTAssertEqual(h.store.folder, data.space.davRoot)
      XCTAssertEqual(h.store.items.first?.id, data.item.id)
      XCTAssertFalse(h.store.searchContextIsCurrent(context))
    }

    func testOpaqueMembershipKeysKeepCanonicallyEquivalentIDsDistinct() {
      XCTAssertNotEqual(
        FavoriteKey(spaceID: "personal", resourceID: "caf\u{00e9}"),
        FavoriteKey(spaceID: "personal", resourceID: "cafe\u{0301}"))
      XCTAssertNotEqual(
        FavoriteKey(spaceID: "caf\u{00e9}", resourceID: "item"),
        FavoriteKey(spaceID: "cafe\u{0301}", resourceID: "item"))
    }
  }
#endif
