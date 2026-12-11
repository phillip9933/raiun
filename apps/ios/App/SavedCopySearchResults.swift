import Foundation
import RaiunCore

struct SavedCopySearchResults {
  static let displayLimit = 50

  let records: [OfflineRecord]
  let isCapped: Bool

  static func matching(
    _ records: [OfflineRecord], accountID: String, query: String,
    limit: Int = displayLimit
  ) -> Self {
    let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty, limit > 0 else { return Self(records: [], isCapped: false) }
    let matching = records.filter { record in
      record.accountID.utf8.elementsEqual(accountID.utf8)
        && !record.item.isFolder && !record.item.isEncryptedBoundary
        && record.item.name.localizedStandardContains(normalized)
    }.sorted { left, right in
      let order = left.item.name.localizedStandardCompare(right.item.name)
      return order == .orderedSame ? left.id < right.id : order == .orderedAscending
    }
    return Self(records: Array(matching.prefix(limit)), isCapped: matching.count > limit)
  }

  /// Returns the current row, and rejects stale, ambiguous, or byte-distinct identities.
  static func currentRecord(
    _ captured: OfflineRecord, in records: [OfflineRecord], accountID: String, query: String
  ) -> OfflineRecord? {
    let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard captured.accountID.utf8.elementsEqual(accountID.utf8),
      !normalized.isEmpty, !captured.item.isFolder, !captured.item.isEncryptedBoundary,
      captured.item.name.localizedStandardContains(normalized)
    else { return nil }
    let matches = records.filter { record in
      record.accountID.utf8.elementsEqual(accountID.utf8)
        && record.id.utf8.elementsEqual(captured.id.utf8)
    }
    guard matches.count == 1, let current = matches.first,
      current.spaceID.utf8.elementsEqual(captured.spaceID.utf8),
      current.item.id.utf8.elementsEqual(captured.item.id.utf8),
      current.item.url.absoluteString.utf8.elementsEqual(captured.item.url.absoluteString.utf8),
      !current.item.isFolder, !current.item.isEncryptedBoundary,
      current.item.name.localizedStandardContains(normalized)
    else { return nil }
    return current
  }
}
