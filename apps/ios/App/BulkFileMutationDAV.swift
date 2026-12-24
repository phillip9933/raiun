import Foundation
import RaiunCore

extension OpenCloudClient {
  func applyBulkFileMutation(
    _ item: CloudItem, source: BulkMutationFolder, destination: BulkMutationFolder?,
    placement: URL?, operation: BulkFileOperation, credential: AccessCredential
  ) async throws {
    let children = try await bulkMutationFolder(
      source.url, expectedID: source.itemID, space: source.space, credential: credential)
    let matches = children.filter {
      $0.id.utf8.elementsEqual(item.id.utf8) || $0.url.pathComponents == item.url.pathComponents
    }
    guard matches.count == 1, let current = matches.first, !current.isEncryptedBoundary,
      current.id.utf8.elementsEqual(item.id.utf8),
      current.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8),
      current.name.utf8.elementsEqual(item.name.utf8), current.isFolder == item.isFolder,
      current.etag == item.etag
    else { throw CloudError.preconditionRequired }
    if let destination, let placement {
      let contents = try await bulkMutationFolder(
        destination.url, expectedID: destination.itemID, space: destination.space,
        credential: credential)
      guard !contents.contains(where: { $0.url.pathComponents == placement.pathComponents })
      else { throw CloudError.http(412) }
    }
    switch (operation, destination, placement) {
    case (.copy, let folder?, let url?):
      try await copy(
        item: item, to: url, sourceSpace: source.space, destinationSpace: folder.space,
        credential: credential)
    case (.move, let folder?, let url?):
      try await move(
        item: item, to: url, sourceSpace: source.space, destinationSpace: folder.space,
        credential: credential)
    case (.delete, nil, nil):
      if item.isFolder {
        try await verifyOrdinaryBulkDeleteTree(item, space: source.space, credential: credential)
      }
      try await delete(item: item, in: source.space, credential: credential)
    default: throw CloudError.invalidEndpoint
    }
  }
}
