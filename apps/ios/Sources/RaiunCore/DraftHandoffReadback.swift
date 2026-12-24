import Foundation

extension OpenCloudClient {
  /// Only release the separate code after reading the exact encrypted package
  /// from its new Personal root location. A failure never retries the write.
  public func verifyDraftHandoffCopy(
    named name: String, expected: Data, in personal: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard personal.isPersonal == true, personal.isProject != true,
      name.hasPrefix("Raiun-"), name.hasSuffix(".raiundraft"),
      UUID(uuidString: String(name.dropFirst("Raiun-".count).dropLast(".raiundraft".count))) != nil,
      !expected.isEmpty, expected.count <= 257 * 1_024
    else { throw CloudError.invalidResponse }
    let client = scoped(to: requireCurrent, requireExactResponseURL: true)
    let url = try client.childURL(name: name, parent: personal.davRoot, in: personal)
    try await client.verifyDraftHandoffRoot(personal, credential: credential)
    let items = try await client.listing(
      url, space: personal, children: false, expectedID: nil, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard items.count == 1, let item = items.first, !item.isFolder, !item.isEncryptedBoundary,
      !item.id.isEmpty, item.name.utf8.elementsEqual(name.utf8),
      item.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8),
      item.size == Int64(expected.count)
    else { throw CloudError.invalidResponse }
    let etag = try Self.strongETag(item.etag)
    let request = try client.downloadRequest(for: item, in: personal, credential: credential)
    let response = try await client.execute(
      request, expected: [200], maximumResponseBytes: expected.count)
    guard let returned = response.url, response.body == expected else {
      throw CloudError.invalidResponse
    }
    var headers: [String: String] = [:]
    headers["ETag"] = response.etag
    headers["Content-Length"] = response.contentLength
    headers["Content-Range"] = response.contentRange
    headers["Content-Encoding"] = response.contentEncoding
    try FileDownloader.validate(
      FileDownloadMetadata(url: returned, status: response.status, headers: headers),
      source: url, expectedETag: etag, expectedLength: Int64(expected.count))
    try await requireCurrent()
    try Task.checkCancellation()
  }
}
