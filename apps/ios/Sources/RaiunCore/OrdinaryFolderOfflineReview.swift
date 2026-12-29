import Foundation

/// A one-time metadata review. Each content read must still check the current
/// file identity and version.
public struct OrdinaryFolderOfflineReview: Sendable {
  public struct DownloadPlan: Equatable, Sendable {
    public let batches: [[CloudItem]]
    public let savedCount: Int
    public let remainingBytes: Int64
    public let movedFiles: [CloudItem]
    // Keys use the byte spelling of the reviewed file ID.
    public let previousCopies: [Data: OfflineRecord]

    public var remainingCount: Int { batches.reduce(0) { $0 + $1.count } }
  }

  public let accountID: String
  public let space: CloudSpace
  public let root: CloudItem
  public let files: [CloudItem]
  public let totalBytes: Int64
  private let ancestorsByFileID: [Data: [Data]]

  public func ancestorIDs(for item: CloudItem) -> [Data]? {
    ancestorsByFileID[Data(item.id.utf8)]
  }

  /// The protected catalog doubles as the durable per-file receipt. A fresh
  /// review reconciles it with the server, including after process interruption.
  public func downloadPlan(using inventory: [OfflineRecord]) throws -> DownloadPlan {
    let copies = Dictionary(
      grouping: inventory.filter { $0.accountID == accountID && $0.spaceID == space.id },
      by: { $0.item.id })
    var savedCount = 0
    var remainingBytes = totalBytes
    var previousCopies: [Data: OfflineRecord] = [:]
    var batches: [[CloudItem]] = []
    var movedFiles: [CloudItem] = []
    for item in files {
      try Task.checkCancellation()
      if let candidates = copies[item.id] {
        guard candidates.count == 1, let record = candidates.first,
          record.accountID.utf8.elementsEqual(accountID.utf8),
          record.spaceID.utf8.elementsEqual(space.id.utf8),
          record.item.id.utf8.elementsEqual(item.id.utf8)
        else { throw OfflineCatalogError.invalidRecord }
        previousCopies[Data(item.id.utf8)] = record
        guard record.item.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8)
        else {
          movedFiles.append(item)
          remainingBytes -= item.size ?? 0
          continue
        }
        if record.item.size == item.size,
          record.item.etag.map({ Data($0.utf8) }) == item.etag.map({ Data($0.utf8) })
        {
          savedCount += 1
          remainingBytes -= item.size ?? 0
          continue
        }
      }
      if batches.isEmpty || batches.last?.count == OrdinaryFileBatchDownloadPolicy.maximumCount {
        batches.append([item])
      } else {
        batches[batches.count - 1].append(item)
      }
    }
    return DownloadPlan(
      batches: batches, savedCount: savedCount, remainingBytes: remainingBytes,
      movedFiles: movedFiles,
      previousCopies: previousCopies)
  }

  static func collect(
    accountID: String, space: CloudSpace, root: CloudItem,
    children: (CloudItem) async throws -> [CloudItem]
  ) async throws -> Self {
    // Keep the ordinary-tree metadata limits and reject incomplete inventories.
    var pending = [(item: root, ancestors: [Data(root.id.utf8)])]
    var ids: Set<Data> = [Data(root.id.utf8)]
    var paths: Set<Data> = [Data(root.url.absoluteString.utf8)]
    var entries = 1
    var folders = 1
    var files: [CloudItem] = []
    var ancestorsByFileID: [Data: [Data]] = [:]
    var total: Int64 = 0
    while let directory = pending.popLast() {
      try Task.checkCancellation()
      for child in try await children(directory.item) {
        try Task.checkCancellation()
        let id = Data(child.id.utf8)
        guard !id.isEmpty, ids.insert(id).inserted,
          paths.insert(Data(child.url.absoluteString.utf8)).inserted
        else { throw OrdinaryPlacementError.unverifiedMetadata }
        entries += 1
        guard entries <= 10_000, directory.ancestors.count <= 32 else {
          throw OrdinaryPlacementError.treeLimit
        }
        guard !child.isEncryptedBoundary else { throw OrdinaryPlacementError.encryptedTree }
        if child.isFolder {
          folders += 1
          guard folders <= 128 else { throw OrdinaryPlacementError.treeLimit }
          pending.append((child, directory.ancestors + [id]))
        } else {
          try OrdinaryFileBatchDownloadPolicy.validate([child], folder: directory.item.url)
          guard let length = child.size else { throw CloudError.invalidResponse }
          let (sum, overflow) = total.addingReportingOverflow(length)
          guard !overflow else { throw OrdinaryPlacementError.treeLimit }
          total = sum
          files.append(child)
          ancestorsByFileID[id] = directory.ancestors
        }
      }
    }
    return Self(
      accountID: accountID, space: space, root: root, files: files, totalBytes: total,
      ancestorsByFileID: ancestorsByFileID)
  }
}
