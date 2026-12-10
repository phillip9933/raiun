import Foundation
import RaiunCore

/// Saved-download metadata only: temporary previews, drafts and staging are excluded.
struct OfflineDownloadSummary {
  let count: Int
  let knownBytes: Int64?
  let unknownSizeCount: Int

  init(_ records: [OfflineRecord]) {
    count = records.count
    var bytes: Int64 = 0
    var overflow = false
    var unknown = 0
    for record in records {
      guard let size = record.item.size, size >= 0 else {
        unknown += 1
        continue
      }
      let addition = bytes.addingReportingOverflow(size)
      if addition.overflow { overflow = true } else { bytes = addition.partialValue }
    }
    knownBytes = overflow ? nil : bytes
    unknownSizeCount = unknown
  }
}

struct OfflineDownloadSelection {
  private(set) var records: Set<OfflineRecord> = []

  mutating func toggle(_ record: OfflineRecord, accountID: String) {
    guard record.accountID == accountID else { return }
    if !records.insert(record).inserted { records.remove(record) }
  }

  mutating func retainExisting(_ current: [OfflineRecord]) {
    records.formIntersection(current)
  }
}

struct OfflineDownloadRemovalResult {
  let removed: Int
  let notRemoved: Int
}

/// Match only stable remote identity. Saved versions may be older; record UUIDs
/// are captured separately so confirmation never removes a newer saved copy.
enum OfflineDownloadIdentity {
  static func matching(
    records: [OfflineRecord], items: [CloudItem], accountID: String, spaceID: String
  ) -> Set<OfflineRecord> {
    Set(
      records.filter { record in
        equal(record.accountID, accountID) && equal(record.spaceID, spaceID)
          && !record.item.isFolder && !record.item.isEncryptedBoundary
          && items.contains { item in
            !item.isFolder && !item.isEncryptedBoundary && !item.id.isEmpty
              && equal(record.item.id, item.id)
              && equal(record.item.url.absoluteString, item.url.absoluteString)
          }
      })
  }

  private static func equal(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.elementsEqual(rhs.utf8)
  }
}
