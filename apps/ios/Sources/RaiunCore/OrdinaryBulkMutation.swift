import Foundation

/// A bounded selection of exact ordinary children of one displayed folder.
public enum OrdinaryBulkMutationPolicy {
  public static let maximumCount = OrdinaryFileBatchDownloadPolicy.maximumCount

  public static func validate(_ items: [CloudItem], folder: URL) throws {
    guard (1...maximumCount).contains(items.count) else { throw CloudError.invalidResponse }
    var identities: Set<Data> = []
    var paths: Set<[String]> = []
    for item in items {
      guard !item.isEncryptedBoundary, !item.id.isEmpty, item.id.utf8.count <= 4_096,
        !item.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
        item.name.utf8.elementsEqual(item.url.lastPathComponent.utf8),
        EncryptedRootMetadata.sameCollection(item.url.deletingLastPathComponent(), folder),
        identities.insert(Data(item.id.utf8)).inserted,
        paths.insert(item.url.cloudPathSegments).inserted
      else { throw CloudError.invalidResponse }
      try EndpointPolicy.validateName(item.name)
      _ = try OpenCloudClient.strongETag(item.etag)
    }
  }
}

extension OpenCloudClient {
  /// Recheck the exact DAV identity of the selected folder and ordinary ancestors.
  public func bulkMutationFolder(
    _ url: URL, expectedID: String, space: CloudSpace, credential: AccessCredential,
    includeCreationDate: Bool = false
  ) async throws -> [CloudItem] {
    guard !expectedID.isEmpty else { throw CloudError.invalidResponse }
    try await checkExactOrdinaryFolder(
      url, expectedID: expectedID, in: space, credential: credential)
    return try await listing(
      url, space: space, children: true, expectedID: expectedID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true,
      includeCreationDate: includeCreationDate,
      completeInventory: true)
  }

  /// A folder delete affects descendants. Refuse incomplete inventories, encrypted
  /// boundaries and aliases before handing off to the conditional DELETE.
  public func verifyOrdinaryBulkDeleteTree(
    _ item: CloudItem, space: CloudSpace, credential: AccessCredential
  ) async throws {
    guard item.isFolder, !item.isEncryptedBoundary else { throw CloudError.invalidResponse }
    var pending = [(item: item, depth: 0)]
    var identities: Set<Data> = [Data(item.id.utf8)]
    var paths: Set<[String]> = [item.url.cloudPathSegments]
    var folders = 1
    while let folder = pending.popLast() {
      try Task.checkCancellation()
      let children = try await listing(
        folder.item.url, space: space, children: true, expectedID: folder.item.id,
        credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true,
        completeInventory: true)
      for child in children {
        try Task.checkCancellation()
        guard !child.isEncryptedBoundary else { throw OrdinaryPlacementError.encryptedTree }
        guard identities.insert(Data(child.id.utf8)).inserted,
          paths.insert(child.url.cloudPathSegments).inserted
        else { throw OrdinaryPlacementError.unverifiedMetadata }
        guard identities.count <= 10_000, folder.depth < 32 else {
          throw OrdinaryPlacementError.treeLimit
        }
        if child.isFolder {
          folders += 1
          guard folders <= 128 else { throw OrdinaryPlacementError.treeLimit }
          pending.append((item: child, depth: folder.depth + 1))
        }
      }
    }
  }
}
