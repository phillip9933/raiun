import Foundation
import RaiunCore

/// Matches a Recents locator to one explicitly saved ordinary file. Recents are
/// never treated as a DAV path; this only selects a local copy in Offline.
enum RecentSavedCopy {
  static func uniqueRecord(
    for locator: RecentFileLocator, account: SavedAccount, records: [OfflineRecord]
  ) -> OfflineRecord? {
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { return nil }
    let matches = records.filter { record in
      record.accountID.utf8.elementsEqual(account.id.utf8)
        && record.spaceID.utf8.elementsEqual(locator.spaceID.utf8)
        && record.item.id.utf8.elementsEqual(locator.resourceID.utf8)
        && record.item.url.absoluteString.utf8.elementsEqual(locator.url.absoluteString.utf8)
        && record.item.name.utf8.elementsEqual(locator.name.utf8)
        && !record.item.isFolder && !record.item.isEncryptedBoundary
    }
    guard matches.count == 1 else { return nil }
    return matches[0]
  }

  /// Only a current, unique history row with an exact local copy can supply an image.
  static func thumbnailRecord(
    for locator: RecentFileLocator, among entries: [RecentFileLocator],
    account: SavedAccount, records: [OfflineRecord]
  ) -> OfflineRecord? {
    guard remainsCurrent(locator, among: entries),
      let record = uniqueRecord(for: locator, account: account, records: records),
      OfflineImageThumbnailAccess.isCandidate(record)
    else { return nil }
    return record
  }

  /// openedAt is refreshed after a preview receipt. Stable membership therefore
  /// uses the exact resource identity fields but deliberately excludes that date.
  static func sameResource(_ left: RecentFileLocator, _ right: RecentFileLocator) -> Bool {
    left.accountID.utf8.elementsEqual(right.accountID.utf8)
      && left.server.absoluteString.utf8.elementsEqual(right.server.absoluteString.utf8)
      && left.spaceID.utf8.elementsEqual(right.spaceID.utf8)
      && left.resourceID.utf8.elementsEqual(right.resourceID.utf8)
      && left.url.absoluteString.utf8.elementsEqual(right.url.absoluteString.utf8)
      && left.name.utf8.elementsEqual(right.name.utf8)
  }

  static func remainsCurrent(
    _ locator: RecentFileLocator, among entries: [RecentFileLocator]
  ) -> Bool {
    let matches = entries.filter { sameResource(locator, $0) }
    return matches.count == 1
  }
}
