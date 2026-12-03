#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  private enum FavoritesJournalFailure: Error { case intent, cleanup, ordering }

  @MainActor
  private final class FavoritesRemovalJournal {
    let root: URL
    let account: SavedAccount
    var failIntent = false
    var failCleanup = false
    private(set) var checkedIntent = false
    private var file: URL { root.appendingPathComponent("accounts.json") }

    init(root: URL, account: SavedAccount) throws {
      self.root = root
      self.account = account
      try JSONEncoder().encode([account]).write(
        to: file, options: [.atomic, .completeFileProtection])
    }

    var store: AccountRemovalStore<SavedAccount> {
      AccountRemovalStore(
        load: { try Data(contentsOf: self.file) },
        save: {
          if self.failIntent { throw FavoritesJournalFailure.intent }
          try $0.write(to: self.file, options: [.atomic, .completeFileProtection])
        },
        deleteCredential: { id in
          let persisted =
            try JSONSerialization.jsonObject(with: Data(contentsOf: self.file)) as? [String: Any]
          guard (persisted?["pendingRemovalIDs"] as? [String])?.contains(id) == true,
            (persisted?["accounts"] as? [[String: Any]])?.contains(where: {
              $0["id"] as? String == id
            }) == false
          else { throw FavoritesJournalFailure.ordering }
          self.checkedIntent = true
          // Same first cleanup as FileLibraryDisk.removeAccount, in an isolated root.
          try FavoriteInventoryStore(root: self.root).removeAccount(accountID: id)
          if self.failCleanup { throw FavoritesJournalFailure.cleanup }
        })
    }
  }

  @MainActor
  final class FavoritesRemovalTests: XCTestCase {
    func testFailedDurableIntentLeavesStillAdmittedAccountsFavoritesWritable() async throws {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      _ = try await h.disk.write(snapshot, account: h.data.cloud)
      let journal = try FavoritesRemovalJournal(root: h.root, account: h.data.account)
      await h.store.drainFavorites()
      journal.failIntent = true
      XCTAssertThrowsError(try journal.store.remove(accountID: h.data.accountID)) {
        XCTAssertTrue($0 is FavoritesJournalFailure)
      }
      XCTAssertFalse(journal.checkedIntent)
      XCTAssertTrue(try journal.store.permitsCredentialAccess(accountID: h.data.accountID))
      _ = try await h.disk.write(snapshot, account: h.data.cloud)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertEqual(saved?.rows.count, 1)
    }

    func testCleanupFailureRetainsDurableIntentAndReplaysPermanentCacheTombstone() async throws {
      let h = try FavoritesHarness(test: self)
      let snapshot = try await h.data.snapshot()
      _ = try await h.disk.write(snapshot, account: h.data.cloud)
      let journal = try FavoritesRemovalJournal(root: h.root, account: h.data.account)
      await h.store.drainFavorites()
      journal.failCleanup = true
      XCTAssertThrowsError(try journal.store.remove(accountID: h.data.accountID))
      XCTAssertTrue(journal.checkedIntent)
      XCTAssertFalse(try journal.store.permitsCredentialAccess(accountID: h.data.accountID))
      do {
        _ = try await h.disk.write(snapshot, account: h.data.cloud)
        XCTFail("Permanent tombstone accepted a late write")
      } catch { XCTAssertEqual(error as? FavoriteInventoryStoreError, .accountRemoved) }
      journal.failCleanup = false
      XCTAssertTrue(try journal.store.read().isEmpty)
      let saved = try await h.disk.read(account: h.data.cloud)
      XCTAssertNil(saved)
    }
  }
#endif
