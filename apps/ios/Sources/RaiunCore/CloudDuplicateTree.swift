import Foundation

extension OpenCloudClient {
  /// Compare eligible files across ordinary descendants using DAV metadata only.
  public func compareCloudFilesInTree(
    folder: URL, folderID: String, in space: CloudSpace, credential: AccessCredential,
    showHidden: Bool, includesFile: @Sendable (CloudItem) -> Bool,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudDuplicateReport {
    try await requireCurrent()
    let reader = scoped(to: requireCurrent, requireExactResponseURL: true)
    try await reader.verifyNewTextDraftFolder(
      folder, expectedID: folderID, in: space, credential: credential)
    let root = CloudDuplicateTree.Folder(id: folderID, url: folder, depth: 0)
    let first = try await reader.duplicateTree(
      root, in: space, credential: credential, showHidden: showHidden,
      includesFile: includesFile, collectChecksums: true)
    let final = try await reader.duplicateTree(
      root, in: space, credential: credential, showHidden: showHidden,
      includesFile: includesFile, collectChecksums: false)
    // A listing is current only for its checked versions. Never display a partial scan.
    guard first.versions == final.versions else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return try first.report()
  }

  private func duplicateTree(
    _ root: CloudDuplicateTree.Folder, in space: CloudSpace, credential: AccessCredential,
    showHidden: Bool, includesFile: @Sendable (CloudItem) -> Bool, collectChecksums: Bool
  ) async throws -> CloudDuplicateTree {
    var tree = CloudDuplicateTree(root: root)
    var pending = [root]
    while let folder = pending.popLast() {
      try Task.checkCancellation()
      var evidence: [Data: [String: String]] = [:]
      let inspect: ((CloudItem, [String: String]) throws -> Void)? =
        collectChecksums
        ? { item, checksums in
          if !checksums.isEmpty, (try? Self.strongETag(item.etag)) != nil {
            evidence[Data(item.id.utf8)] = checksums
          }
        } : nil
      let children = try await listing(
        folder.url, space: space, children: true, expectedID: folder.id,
        credential: credential, requireExactSelf: true, completeInventory: true,
        inspectChecksums: inspect)
      for child in children {
        try Task.checkCancellation()
        let visible = !child.isEncryptedBoundary && (showHidden || !child.name.hasPrefix("."))
        if let next = try tree.add(
          child, below: folder, include: visible && (child.isFolder || includesFile(child)),
          checksums: evidence[Data(child.id.utf8)])
        {
          pending.append(next)
        }
      }
    }
    return tree
  }
}

private struct CloudDuplicateTree {
  struct Folder {
    let id: String
    let url: URL
    let depth: Int
  }

  struct Version: Equatable {
    let path: Data
    let name: Data
    let etag: Data?
    let size: Int64?
    let isFolder: Bool

    init(_ item: CloudItem) {
      path = Data(item.url.absoluteString.utf8)
      name = Data(item.name.utf8)
      etag = item.etag.map { Data($0.utf8) }
      size = item.size
      isFolder = item.isFolder
    }
  }

  private var seenIDs: Set<Data>
  private var folders = 1
  private var files: [CloudItem] = []
  private var evidence: [Data: [String: String]] = [:]
  private(set) var versions: [Data: Version] = [:]

  init(root: Folder) {
    seenIDs = [Data(root.id.utf8)]
  }

  mutating func add(
    _ item: CloudItem, below parent: Folder, include: Bool, checksums: [String: String]?
  ) throws -> Folder? {
    let id = Data(item.id.utf8)
    guard seenIDs.insert(id).inserted else { throw CloudError.invalidResponse }
    guard seenIDs.count <= 10_000, item.url.absoluteString.utf8.count <= 4_096 else {
      throw OrdinaryPlacementError.treeLimit
    }
    guard include else { return nil }
    versions[id] = Version(item)
    if item.isFolder {
      guard folders < 128, parent.depth < 32 else { throw OrdinaryPlacementError.treeLimit }
      folders += 1
      return Folder(id: item.id, url: item.url, depth: parent.depth + 1)
    }
    guard files.count < 2_048 else { throw OrdinaryPlacementError.treeLimit }
    files.append(item)
    evidence[id] = checksums
    return nil
  }

  func report() throws -> CloudDuplicateReport {
    var counts: [Int64: Int] = [:]
    for file in files {
      if let size = file.size, size > 0 { counts[size, default: 0] += 1 }
    }
    let candidates = files.filter { file in
      guard let size = file.size, size >= 0 else { return true }
      return counts[size, default: 0] > 1
    }
    return try CloudDuplicateReport.compare(
      candidates: candidates.sorted {
        $0.url.absoluteString.utf8.lexicographicallyPrecedes($1.url.absoluteString.utf8)
      },
      checksums: evidence)
  }
}
