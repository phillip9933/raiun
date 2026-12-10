#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class FavoritesMutationTests: XCTestCase {
    func testMutationWaitsForOldRefreshAndItsLateSnapshotCannotOverwriteNewResult() async throws {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      let empty = try await h.data.snapshot(empty: true)
      let gate = FavoritesGate<FavoriteSnapshot>()
      let effects = h.effects
      defer { Task { await gate.release(snapshot) } }
      h.install(snapshot: {
        if await effects.snapshots == 1 { return await gate.value() }
        return empty
      })
      let context = try h.context()
      let refresh = Task { await h.store.loadFavorites(context: context, savedFirst: false) }
      try await gate.entered()
      let changing = expectation(description: "Mutation queued")
      let observer = h.store.favorites.$phase.sink { if $0 == .changing { changing.fulfill() } }
      defer { observer.cancel() }
      let mutation = Task { await h.store.setFavorite(true, item: h.data.item, context: context) }
      let began = await XCTWaiter().fulfillment(of: [changing], timeout: 5)
      XCTAssertEqual(began, .completed)
      let before = await h.effects.actions
      XCTAssertTrue(before.isEmpty)
      await gate.release(snapshot)
      await refresh.value
      await mutation.value
      let actions = await h.effects.actions
      let fetched = await h.effects.snapshots
      XCTAssertEqual(actions, [true])
      XCTAssertEqual(fetched, 2)
      XCTAssertEqual(h.store.favorites.provenance, .checked)
      XCTAssertEqual(h.store.favorites.listing?.rows.count, 0)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertEqual(saved?.rows.count, 0)
    }

    func testAcknowledgedChangeWithFailedRefreshRetainsSavedListAndDoesNotRetryAction() async throws
    {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      h.install(snapshot: { snapshot })
      let context = try h.context()
      await h.store.loadFavorites(context: context)
      h.install(snapshot: { throw FavoriteInventoryError.incompleteResponse })
      await h.store.setFavorite(false, item: h.data.item, context: context)
      let actions = await h.effects.actions
      XCTAssertEqual(actions, [false])
      XCTAssertEqual(h.store.favorites.provenance, .saved)
      XCTAssertEqual(h.store.favorites.listing?.rows.count, 1)
      XCTAssertEqual(
        h.store.favorites.failure, AccountFavoritesError.refreshAfterChange.localizedDescription)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertEqual(saved?.rows.count, 1)
    }

    func testCancelledCredentialReturnCannotStartMutation() async throws {
      let h = try FavoritesHarness(test: self)
      let data = h.data
      let gate = FavoritesGate<AccessCredential>()
      defer { Task { await gate.release(.bearer("fixture-only")) } }
      h.install(snapshot: { try await data.snapshot() }, authorization: { await gate.value() })
      let context = try h.context()
      let task = Task { await h.store.setFavorite(true, item: data.item, context: context) }
      try await gate.entered()
      await h.store.goBack()
      await gate.release(.bearer("fixture-only"))
      await task.value
      let actions = await h.effects.actions
      let snapshots = await h.effects.snapshots
      XCTAssertTrue(actions.isEmpty)
      XCTAssertEqual(snapshots, 0)
      XCTAssertNil(h.store.favorites.listing)
    }

    func testFolderFavoriteCanBeLocatedAndRemoved() async throws {
      let data = FavoritesHostData(folder: true)
      let h = try FavoritesHarness(test: self, data: data)
      h.install(snapshot: { try await data.snapshot() })
      let context = try h.context()
      await h.store.loadFavorites(context: context)
      let locator = try XCTUnwrap(h.store.favorites.listing?.rows.first?.locator)
      let shown = await h.store.showFavorite(locator, context: context)
      XCTAssertTrue(shown)
      XCTAssertEqual(h.store.items.first?.isFolder, true)
      let newContext = try h.context()
      h.install(snapshot: { try await data.snapshot(empty: true) })
      await h.store.removeFavorite(locator, context: newContext)
      let actions = await h.effects.actions
      XCTAssertEqual(actions, [false])
      XCTAssertEqual(h.store.favorites.provenance, .checked)
      XCTAssertTrue(h.store.favorites.listing?.rows.isEmpty == true)
    }

    func testRemovalDrainsLateRefreshWithoutTombstoningBeforeDurableJournalIntent() async throws {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      let gate = FavoritesGate<FavoriteSnapshot>()
      defer { Task { await gate.release(snapshot) } }
      h.install(snapshot: { await gate.value() })
      let context = try h.context()
      let refresh = Task { await h.store.loadFavorites(context: context, savedFirst: false) }
      try await gate.entered()
      let other = FavoritesHostData()
      h.store.adoptUITest(account: other.account, space: other.space, items: [])
      let entered = expectation(description: "Removal started")
      let removal = Task {
        entered.fulfill()
        await h.store.drainFavorites()
      }
      let began = await XCTWaiter().fulfillment(of: [entered], timeout: 5)
      XCTAssertEqual(began, .completed)
      let marker = h.root.appendingPathComponent(
        "Favorites/\(h.data.accountID.lowercased())/removed")
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
      await gate.release(snapshot)
      await refresh.value
      await removal.value
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
      // A crash here has no durable removal intent. The still-saved account must
      // retain a usable cache, instead of inheriting a permanent removal marker.
      _ = try await h.disk.write(snapshot, account: h.data.cloud)
      XCTAssertNil(h.store.favorites.listing)
    }
  }
#endif
