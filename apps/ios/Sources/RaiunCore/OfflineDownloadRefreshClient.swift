import Foundation

public enum OfflineDownloadRefresh: Equatable, Sendable {
  case unchanged
  case updated(CloudItem, CloudSpace)
}

/// Performs a read-only identity and version check for an existing offline file.
/// It does not download, replace or otherwise mutate local or remote data.
public struct OfflineDownloadRefreshClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func review(
    _ record: OfflineRecord, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> OfflineDownloadRefresh {
    try Task.checkCancellation()
    guard record.accountID.utf8.elementsEqual(account.id.utf8),
      !record.spaceID.isEmpty, !record.item.id.isEmpty,
      !record.item.isFolder, !record.item.isEncryptedBoundary,
      let oldSize = record.item.size, oldSize >= 0
    else { throw SearchHydrationError.invalidLocator }

    let oldETag = try OpenCloudClient.strongETag(record.item.etag)
    let scoped = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    let locator = RecentFileLocator(
      accountID: record.accountID, server: account.server, spaceID: record.spaceID,
      resourceID: record.item.id, url: record.item.url, name: record.item.name,
      openedAt: record.savedAt)
    try await requireCurrent()
    let location = try await SearchHydrator(account: account, transport: scoped).resolve(
      locator, credential: credential)
    try await requireCurrent()

    let current = location.item
    guard location.accountID.utf8.elementsEqual(record.accountID.utf8),
      location.space.id.utf8.elementsEqual(record.spaceID.utf8),
      current.id.utf8.elementsEqual(record.item.id.utf8),
      current.url.absoluteString.utf8.elementsEqual(record.item.url.absoluteString.utf8),
      current.name.utf8.elementsEqual(record.item.name.utf8),
      !current.isFolder, !current.isEncryptedBoundary,
      let currentSize = current.size, currentSize >= 0
    else { throw SearchHydrationError.staleResource }

    let currentETag = try OpenCloudClient.strongETag(current.etag)
    try Task.checkCancellation()
    if currentETag.utf8.elementsEqual(oldETag.utf8) {
      guard currentSize == oldSize else { throw SearchHydrationError.staleResource }
      return .unchanged
    }
    return .updated(current, location.space)
  }
}
