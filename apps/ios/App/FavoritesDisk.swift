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
  let sortKey: FavoriteSortKey
  var title: String { sortKey.name }

  /// The REPORT locator is never a download URL. Use only the exact local
  /// record, and withhold its image if the listed size or date has changed.
  func savedThumbnail(account: SavedAccount, records: [OfflineRecord]) -> OfflineRecord? {
    guard !locator.url.hasDirectoryPath, locator.accountID.utf8.elementsEqual(account.id.utf8)
    else { return nil }
    var match: OfflineRecord?
    for record in records
    where record.accountID.utf8.elementsEqual(account.id.utf8)
      && record.spaceID.utf8.elementsEqual(locator.space.id.utf8)
      && record.item.id.utf8.elementsEqual(locator.resourceID.utf8)
    {
      guard match == nil,
        record.item.url.absoluteString.utf8.elementsEqual(locator.url.absoluteString.utf8),
        record.item.name.utf8.elementsEqual(title.utf8),
        sortKey.size == nil || sortKey.size == record.item.size,
        sortKey.modifiedAt == nil || sortKey.modifiedAt == record.item.modifiedAt,
        OfflineImageThumbnailAccess.isCandidate(record)
      else { return nil }
      match = record
    }
    return match
  }

  init(locator: FavoriteLocator) {
    self.locator = locator
    let id = FavoriteKey(spaceID: locator.space.id, resourceID: locator.resourceID)
    self.id = id
    let metadata = locator.sortMetadata
    sortKey = FavoriteSortKey(
      name: locator.url.lastPathComponent, spaceID: id.spaceID, resourceID: id.resourceID,
      modifiedAt: metadata?.modifiedAt, createdAt: metadata?.createdAt,
      size: metadata?.byteCount, contentType: metadata?.contentType)
  }
}

struct FavoritesListing: Sendable {
  let id = UUID()
  let rows: [FavoriteRow]
  let keys: Set<FavoriteKey>
  let fetchedAt: Date
  let availableSorts: Set<BrowserFolderSort.Criterion>

  init(locators: [FavoriteLocator], fetchedAt: Date) throws {
    var rows: [FavoriteRow] = []
    rows.reserveCapacity(locators.count)
    var keys = Set<FavoriteKey>()
    var availableSorts: Set<BrowserFolderSort.Criterion> = [.name]
    for (index, locator) in locators.enumerated() {
      if index.isMultiple(of: 1_024) { try Task.checkCancellation() }
      let row = FavoriteRow(locator: locator)
      rows.append(row)
      keys.insert(row.id)
      if row.sortKey.modifiedAt != nil { availableSorts.insert(.dateModified) }
      if row.sortKey.createdAt != nil { availableSorts.insert(.dateCreated) }
      if row.sortKey.size != nil { availableSorts.insert(.size) }
      if row.sortKey.type != nil { availableSorts.insert(.fileType) }
    }
    self.availableSorts = availableSorts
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
