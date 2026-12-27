import Foundation

extension OpenCloudClient {
  /// Verify the chosen parent and exactly one ordinary child before reading back a new copy.
  public func verifyGeneratedDocumentCopy(
    at url: URL, in space: CloudSpace, parent: URL, parentID: String, credential: AccessCredential,
    bytes: Data, richNote: Bool, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await requireCurrent()
    let items = try await galleryChildren(
      at: parent, expectedID: parentID, in: space, credential: credential,
      requireCurrent: requireCurrent)
    let matches = items.filter { $0.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) }
    guard matches.count == 1, let item = matches.first,
      !item.isFolder, !item.isEncryptedBoundary, item.size == Int64(bytes.count)
    else { throw CloudError.invalidResponse }
    let request = try downloadRequest(for: item, in: space, credential: credential)
    let reader = TextEditorReader(account: account)
    let received: Data
    if richNote {
      received = try await reader.readPreparedCloudNote(request, for: item).encodedBytes
    } else {
      received = try await reader.readPreparedVersion(request, for: item).encodedBytes
    }
    try await requireCurrent()
    guard bytes == received else { throw CloudError.invalidResponse }
  }
}
