import Foundation
import RaiunCore

/// One private owner serializes the bounded MRU file away from the main actor.
/// Account-removal journal cleanup uses the same store only after all jobs drain.
actor RecentsDisk {
  private let store: RecentFilesStore

  init(root: URL) throws { store = try RecentFilesStore(root: root) }

  func read(account: CloudAccount) throws -> [RecentFileLocator] {
    try Task.checkCancellation()
    let result = try store.read(account: account)
    try Task.checkCancellation()
    return result
  }

  func record(account: CloudAccount, record: OfflineRecord, presentedAt: Date) throws
    -> [RecentFileLocator]
  {
    try Task.checkCancellation()
    try store.record(account: account, record: record, presentedAt: presentedAt)
    try Task.checkCancellation()
    return try store.read(account: account)
  }

  func forget(_ locator: RecentFileLocator, account: CloudAccount) throws -> [RecentFileLocator] {
    try Task.checkCancellation()
    try store.forget(locator, account: account)
    try Task.checkCancellation()
    return try store.read(account: account)
  }
}
