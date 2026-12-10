import Foundation
import RaiunCore

/// History classification and identity only; eligibility is never account admission.
enum TransferDownloadRetryPolicy {
  static func needsAttention(_ entry: TransferEntry) -> Bool {
    entry.status == .failed || entry.status == .interrupted
  }

  static func eligible(_ entry: TransferEntry) -> Bool {
    guard entry.transferDirection == .download, entry.uploadFailure == nil, needsAttention(entry)
    else { return false }
    return
      (try? OrdinaryFileBatchDownloadPolicy.validate(
        [entry.item], folder: entry.item.url.deletingLastPathComponent())) != nil
  }

  static func same<Value: Encodable>(_ lhs: Value, _ rhs: Value) -> Bool {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard let left = try? encoder.encode(lhs), let right = try? encoder.encode(rhs) else {
      return false
    }
    return left == right
  }

  /// An exact saved source version needs no new GET. This is an enqueue gate,
  /// never a running-transfer admission check (its own commit creates a copy).
  static func alreadySaved(_ entry: TransferEntry, records: [OfflineRecord]) -> Bool {
    records.contains { record in
      !record.item.isFolder && !record.item.isEncryptedBoundary
        && record.accountID.utf8.elementsEqual(entry.accountID.utf8)
        && record.spaceID.utf8.elementsEqual(entry.space.id.utf8)
        && record.item.id.utf8.elementsEqual(entry.item.id.utf8)
        && record.item.url.absoluteString.utf8.elementsEqual(entry.item.url.absoluteString.utf8)
        && record.item.size == entry.item.size
        && record.item.etag.map { Data($0.utf8) } == entry.item.etag.map { Data($0.utf8) }
    }
  }
}
