import Foundation
import RaiunCore

struct FavoriteKey: Hashable, Sendable {
  let spaceID: Data
  let resourceID: Data

  init(spaceID: String, resourceID: String) {
    self.spaceID = Data(spaceID.utf8)
    self.resourceID = Data(resourceID.utf8)
  }
}

struct FavoriteRow: Identifiable, Sendable {
  let locator: FavoriteLocator
  let id: FavoriteKey
  var title: String { locator.url.lastPathComponent }

  init(locator: FavoriteLocator) {
    self.locator = locator
    id = FavoriteKey(spaceID: locator.space.id, resourceID: locator.resourceID)
  }
}

struct FavoritesListing: Sendable {
  let rows: [FavoriteRow]
  let keys: Set<FavoriteKey>
  let fetchedAt: Date

  init(locators: [FavoriteLocator], fetchedAt: Date) throws {
    var rows: [FavoriteRow] = []
    var keys = Set<FavoriteKey>()
    for (index, locator) in locators.enumerated() {
      if index.isMultiple(of: 1_024) { try Task.checkCancellation() }
      let row = FavoriteRow(locator: locator)
      rows.append(row)
      keys.insert(row.id)
    }
    self.rows = rows
    self.keys = keys
    self.fetchedAt = fetchedAt
  }
}

/// One serialized owner keeps large cache decoding/encoding off the main actor.
/// Ordinary removal drains all work before the synchronous journal repeats removal.
actor FavoritesDisk {
  private let store: FavoriteInventoryStore

  init(root: URL) throws { store = try FavoriteInventoryStore(root: root) }

  func read(account: CloudAccount) throws -> FavoritesListing? {
    try Task.checkCancellation()
    guard let saved = try store.read(account: account) else { return nil }
    try Task.checkCancellation()
    return try FavoritesListing(locators: saved.locators, fetchedAt: saved.fetchedAt)
  }

  func write(_ snapshot: FavoriteSnapshot, account: CloudAccount) throws -> FavoritesListing {
    try Task.checkCancellation()
    let date = Date()
    try store.write(snapshot, for: account, fetchedAt: date)
    try Task.checkCancellation()
    return try FavoritesListing(locators: snapshot.locators, fetchedAt: date)
  }
}
