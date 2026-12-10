import Foundation

/// A one-time metadata review, not a folder pin or an atomic server snapshot.
/// Content reads must still recheck each file with checkedDownloadRequest.
public struct OrdinaryFolderOfflineReview: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let root: CloudItem
  public let files: [CloudItem]
  public let totalBytes: Int64

  static func collect(
    accountID: String, space: CloudSpace, root: CloudItem,
    children: (CloudItem) async throws -> [CloudItem]
  ) async throws -> Self {
    // Match the existing ordinary-tree metadata limits; file downloads retain
    // the smaller current-file batch limit. No partial manifest is returned.
    var pending = [(item: root, depth: 0)]
    var ids: Set<Data> = [Data(root.id.utf8)]
    var paths: Set<Data> = [Data(root.url.absoluteString.utf8)]
    var entries = 1
    var folders = 1
    var files: [CloudItem] = []
    var total: Int64 = 0
    while let directory = pending.popLast() {
      try Task.checkCancellation()
      for child in try await children(directory.item) {
        try Task.checkCancellation()
        guard !child.id.isEmpty, ids.insert(Data(child.id.utf8)).inserted,
          paths.insert(Data(child.url.absoluteString.utf8)).inserted
        else { throw OrdinaryPlacementError.unverifiedMetadata }
        entries += 1
        guard entries <= 10_000, directory.depth + 1 <= 32 else {
          throw OrdinaryPlacementError.treeLimit
        }
        guard !child.isEncryptedBoundary else { throw OrdinaryPlacementError.encryptedTree }
        if child.isFolder {
          folders += 1
          guard folders <= 128 else { throw OrdinaryPlacementError.treeLimit }
          pending.append((child, directory.depth + 1))
        } else {
          try OrdinaryFileBatchDownloadPolicy.validate([child], folder: directory.item.url)
          guard files.count < OrdinaryFileBatchDownloadPolicy.maximumCount else {
            throw OrdinaryPlacementError.treeLimit
          }
          guard let length = child.size else { throw CloudError.invalidResponse }
          let (sum, overflow) = total.addingReportingOverflow(length)
          guard !overflow else { throw OrdinaryPlacementError.treeLimit }
          total = sum
          files.append(child)
        }
      }
    }
    return Self(accountID: accountID, space: space, root: root, files: files, totalBytes: total)
  }
}

/// Checks owner authority on both sides of every transport await, including
/// Graph pagination and ancestor proof. The owner supplies scene/account checks.
struct OrdinaryFolderReviewTransport: HTTPTransport {
  let base: any HTTPTransport
  let requireCurrent: @Sendable () async throws -> Void

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    let response = try await base.send(request, maximumResponseBytes: maximumResponseBytes)
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    return response
  }
}
