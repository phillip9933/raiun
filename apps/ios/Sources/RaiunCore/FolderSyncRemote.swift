import CryptoKit
import Foundation

extension OpenCloudClient {
  /// Restoring a deleted path can race another client's restore. HEAD and the
  /// final response cannot prove that a conditional create is atomic through
  /// publication. No current server discovery field guarantees that behavior.
  public var supportsAtomicSyncCreation: Bool { false }

  /// The complete Depth 1 inventory can prove absence. A display listing cannot.
  public func folderSyncInventory(
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncReview.Inventory<FolderSyncDecision.Remote> {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let items = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential)
    let entries = items.map { item in
      let observation: FolderSyncDecision.Observation<FolderSyncDecision.Remote>
      if FolderSyncReview.foldedName(item.name).hasPrefix(".") {
        observation = .unverified
      } else if item.isFolder || item.isEncryptedBoundary {
        observation = .nonFile
      } else if let version = Self.folderSyncVersion(item) {
        observation = .file(version)
      } else {
        observation = .unverified
      }
      return FolderSyncReview.Entry(name: item.name, value: observation)
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return FolderSyncReview.Inventory(entries: entries, complete: true)
  }

  /// Returns bytes only for the exact reviewed file in this folder and Space.
  public func folderSyncDownload(
    name: String, expected: FolderSyncDecision.Remote, space: CloudSpace, folder: URL,
    folderID: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Data {
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let items = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential)
    let item = try Self.folderSyncItem(named: name, in: items)
    guard Self.folderSyncVersion(item) == expected else { throw CloudError.preconditionRequired }
    let bytes = try await scoped.readFolderSyncItem(
      item, version: expected, space: space, folder: folder, folderID: folderID,
      credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    return bytes
  }

  /// Sends one conditional create. If a later check fails, the caller must review again.
  /// The deployment must enforce If-None-Match for the entire PUT operation.
  public func folderSyncUpload(
    name: String, bytes: Data, space: CloudSpace, folder: URL, folderID: String,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    guard bytes.count <= FolderSyncReview.maximumFileBytes else {
      throw CloudError.responseTooLarge
    }
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let destination = try scoped.childURL(name: name, parent: folder, in: space)
    let before = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential)
    let folded = FolderSyncReview.foldedName(name)
    guard !before.contains(where: { FolderSyncReview.foldedName($0.name) == folded }) else {
      throw FileUploadError.destinationOccupied
    }
    var head = try scoped.request(destination, method: "HEAD", credential: credential)
    head.setValue("no-store, no-cache", forHTTPHeaderField: "Cache-Control")
    let absent = try await scoped.execute(head, expected: [404], maximumResponseBytes: 1)
    guard absent.body.isEmpty, absent.contentRange == nil else { throw CloudError.invalidResponse }

    var put = try scoped.uploadRequest(
      to: destination, in: space, length: Int64(bytes.count),
      contentType: "application/octet-stream",
      condition: .createOnly, credential: credential)
    put.httpBody = bytes
    // HTTP 200/204 cannot distinguish create from overwrite on an unverified server.
    let created = try await scoped.execute(put, expected: [201], maximumResponseBytes: 64 * 1_024)
    guard created.contentRange == nil else { throw CloudError.invalidResponse }
    let after = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential)
    let item = try Self.folderSyncItem(named: name, in: after)
    guard let version = Self.folderSyncVersion(item), item.size == Int64(bytes.count),
      created.etag.map({ $0.utf8.elementsEqual(version.etag.utf8) }) ?? true
    else { throw CloudError.preconditionRequired }
    let returned = try await scoped.readFolderSyncItem(
      item, version: version, space: space, folder: folder, folderID: folderID,
      credential: credential)
    guard returned == bytes else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return version
  }

  /// Sends one reviewed replacement. An uncertain result requires a new comparison.
  public func folderSyncUploadEdit(
    name: String, bytes: Data, previous: FolderSyncDecision.Baseline, space: CloudSpace,
    folder: URL, folderID: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    guard bytes.count <= FolderSyncReview.maximumFileBytes else {
      throw CloudError.responseTooLarge
    }
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let before = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential)
    let original = try Self.folderSyncItem(named: name, in: before)
    guard Self.folderSyncVersion(original) == previous.remote else {
      throw CloudError.preconditionRequired
    }
    let originalBytes = try await scoped.readFolderSyncItem(
      original, version: previous.remote, space: space, folder: folder, folderID: folderID,
      credential: credential)
    let digest = SHA256.hash(data: originalBytes).map { String(format: "%02x", $0) }.joined()
    guard digest == previous.local.sha256, originalBytes != bytes else {
      throw CloudError.preconditionRequired
    }

    var put = try scoped.uploadRequest(
      to: original.url, in: space, length: Int64(bytes.count),
      contentType: original.listedContentType ?? "application/octet-stream",
      condition: .replace(expectedETag: previous.remote.etag), credential: credential)
    put.httpBody = bytes
    let replaced = try await scoped.execute(
      put, expected: [200, 204], maximumResponseBytes: 64 * 1_024)
    guard replaced.contentRange == nil else { throw CloudError.invalidResponse }
    let after = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential)
    let current = try Self.folderSyncItem(named: name, in: after)
    guard let version = Self.folderSyncVersion(current),
      version.resourceID.utf8.elementsEqual(previous.remote.resourceID.utf8),
      version != previous.remote, current.size == Int64(bytes.count),
      current.url.absoluteString.utf8.elementsEqual(original.url.absoluteString.utf8),
      replaced.etag.map({ $0.utf8.elementsEqual(version.etag.utf8) }) ?? true
    else { throw CloudError.preconditionRequired }
    let returned = try await scoped.readFolderSyncItem(
      current, version: version, space: space, folder: folder, folderID: folderID,
      credential: credential)
    guard returned == bytes else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return version
  }
}

extension OpenCloudClient {
  private func folderSyncItems(
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential
  ) async throws -> [CloudItem] {
    try await verifyNewTextDraftFolder(
      folder, expectedID: folderID, in: space, credential: credential)
    let items = try await listing(
      folder, space: space, children: true, expectedID: folderID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard items.count <= 10_000 else { throw CloudError.responseTooLarge }
    // A row whose name cannot be compared may still conceal a destination collision.
    for item in items {
      try Task.checkCancellation()
      try Self.validateFolderSyncSpelling(item.name, allowVaultBoundary: item.isEncryptedBoundary)
    }
    return items
  }

  private func readFolderSyncItem(
    _ item: CloudItem, version: FolderSyncDecision.Remote, space: CloudSpace, folder: URL,
    folderID: String, credential: AccessCredential
  ) async throws -> Data {
    guard let size = item.size, size >= 0, size <= FolderSyncReview.maximumFileBytes else {
      throw CloudError.responseTooLarge
    }
    let request = try downloadRequest(for: item, in: space, credential: credential)
    let source = try FileDownloader.validateRequest(
      request, expectedETag: version.etag, expectedLength: size)
    let response = try await execute(
      request, expected: [200], maximumResponseBytes: max(1, Int(size)))
    guard let url = response.url else { throw FileDownloadError.invalidResponse }
    var headers: [String: String] = [:]
    headers["ETag"] = response.etag
    headers["Content-Length"] = response.contentLength
    headers["Content-Range"] = response.contentRange
    headers["Content-Encoding"] = response.contentEncoding
    try FileDownloader.validate(
      FileDownloadMetadata(url: url, status: response.status, headers: headers), source: source,
      expectedETag: version.etag, expectedLength: size)
    guard response.body.count == size else { throw FileDownloadError.sizeMismatch }

    // An ETag belongs to a representation. The parent and file IDs establish the binding.
    try await verifyNewTextDraftFolder(
      folder, expectedID: folderID, in: space, credential: credential)
    let current = try await listing(
      source, space: space, children: false, expectedID: version.resourceID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard current.count == 1, let verified = current.first, verified.size == size,
      Self.folderSyncVersion(verified) == version
    else { throw CloudError.preconditionRequired }
    try Task.checkCancellation()
    return response.body
  }

  private static func folderSyncItem(named name: String, in items: [CloudItem]) throws -> CloudItem
  {
    let folded = FolderSyncReview.foldedName(name)
    let matches = items.filter { FolderSyncReview.foldedName($0.name) == folded }
    guard matches.count == 1, let item = matches.first, item.name.utf8.elementsEqual(name.utf8)
    else { throw CloudError.preconditionRequired }
    return item
  }

  private static func folderSyncVersion(_ item: CloudItem) -> FolderSyncDecision.Remote? {
    guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size,
      size >= 0, size <= FolderSyncReview.maximumFileBytes
    else { return nil }
    return FolderSyncDecision.Remote(resourceID: item.id, etag: item.etag)
  }

  private static func validateFolderSyncName(_ name: String) throws {
    try validateFolderSyncSpelling(name, allowVaultBoundary: false)
    let folded = FolderSyncReview.foldedName(name)
    guard !folded.hasPrefix("."), !folded.hasPrefix("raiun server copy-") else {
      throw CloudError.invalidName
    }
  }

  private static func validateFolderSyncSpelling(_ name: String, allowVaultBoundary: Bool) throws {
    guard name.utf8.count <= 255 else { throw CloudError.invalidName }
    for spelling in [name, FolderSyncReview.foldedName(name)] {
      guard spelling == spelling.trimmingCharacters(in: .whitespacesAndNewlines) else {
        throw CloudError.invalidName
      }
      do {
        try EndpointPolicy.validateName(spelling)
      } catch CloudError.vaultUnsupported where allowVaultBoundary {
        // It still blocks another file at this name.
      }
    }
  }
}
