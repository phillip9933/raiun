import Foundation

extension OpenCloudClient {
  /// Requires a current ordinary note and ordinary ancestors before a versioned replacement.
  public func checkCloudNoteForReplacement(
    _ item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws {
    try TextEditorReader.validateCloudNoteSource(item)
    try await checkOrdinaryDocumentAppItem(item, in: space, credential: credential)
  }
}
