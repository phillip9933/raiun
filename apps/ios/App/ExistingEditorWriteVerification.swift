import Foundation
import RaiunCore

extension AppStore {
  /// Resolve the original resource again and compare its exact bounded contents.
  /// A response without a new strong version cannot verify a replacement.
  func verifyExistingEditorWrite(
    _ target: FileActionsTarget, previousETag: String, expectedBytes: Data, richNote: Bool,
    credential: AccessCredential, requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws {
    try requireCurrent()
    let saved = target.session.account
    let account = CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
    let admission = try appLock.captureAdmission()
    let metadata = browsingTransport(saved, admission: admission, requireCurrent: requireCurrent)
    let hydrator = SearchHydrator(account: account, transport: metadata)
    let client = makeClient(saved)
    let reader = TextEditorReader(account: account)
    try await checkedSearchResult(context: target.session) {
      let latest = try await hydrator.resolveOrdinaryFile(
        id: target.item.id, url: target.item.url, in: target.space, credential: credential)
      let item = latest.item
      try await requireCurrent()
      let request = try client.downloadRequest(for: item, in: latest.space, credential: credential)
      guard let tag = request.value(forHTTPHeaderField: "If-Match"),
        !tag.utf8.elementsEqual(previousETag.utf8), item.size == Int64(expectedBytes.count)
      else { throw TextEditingAdmissionError.unavailable }
      let returned: Data
      if richNote {
        returned = try await reader.readPreparedCloudNote(request, for: item).encodedBytes
      } else {
        returned = try await reader.readPreparedVersion(request, for: item).encodedBytes
      }
      try await requireCurrent()
      guard returned == expectedBytes else { throw TextEditingAdmissionError.unavailable }
    }
    try requireCurrent()
  }
}
