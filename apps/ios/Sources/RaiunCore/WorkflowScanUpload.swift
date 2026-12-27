import CryptoKit
import Foundation

/// Carries a logical filename for review and an independent resource-ID address for I/O.
public struct WorkflowScanUpload: Sendable {
  private let binding: WorkflowFolderBinding
  private let addressedSpace: CloudSpace
  public let logicalURL: URL
  private let addressedURL: URL

  public init(binding: WorkflowFolderBinding, name: String, account: CloudAccount) throws {
    try binding.validate(for: account, role: .inbox)
    let policy = try EndpointPolicy(server: account.server)
    let captured = binding.space
    guard let spaceKey = captured.davRoot.cloudPathSegments.last else {
      throw WorkflowFolderError.unavailable
    }
    let spaceParts = spaceKey.split(separator: "$", omittingEmptySubsequences: false)
    guard spaceParts.count == 2, spaceParts.allSatisfy(Self.validIDPart) else {
      throw WorkflowFolderError.unavailable
    }
    let atRoot = EncryptedRootMetadata.sameCollection(binding.folder, captured.davRoot)
    let id = binding.folderID
    let items = id.split(separator: "!", omittingEmptySubsequences: false)
    let validNode =
      items.count == 2 && items[0].utf8.elementsEqual(spaceKey.utf8)
      && Self.validIDPart(items[1])
    let rootNode = validNode && items[1].utf8.elementsEqual(spaceParts[1].utf8)
    guard atRoot ? (rootNode || id.utf8.elementsEqual(spaceKey.utf8)) : (validNode && !rootNode)
    else { throw WorkflowFolderError.unavailable }
    let base = account.server.appendingPathComponent("dav/spaces", isDirectory: true)
    let addressedRoot =
      atRoot ? captured.davRoot : base.appendingPathComponent(id, isDirectory: true)
    try policy.davRoot(addressedRoot)
    self.binding = binding
    addressedSpace = CloudSpace(
      id: captured.id, name: captured.name, davRoot: addressedRoot, rootItemID: id,
      isProject: captured.isProject, isPersonal: captured.isPersonal)
    logicalURL = try policy.child(name: name, parent: binding.folder, root: captured.davRoot)
    addressedURL = try policy.child(name: name, parent: addressedRoot, root: addressedRoot)
  }

  public func verifyDestination(
    using client: OpenCloudClient, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    _ = try await client.verifyWorkflowFolder(
      binding, credential: credential, requireCurrent: requireCurrent)
    let reader = client.scoped(to: requireCurrent, requireExactResponseURL: true)
    let listed = try await reader.listing(
      addressedSpace.davRoot, space: addressedSpace, children: false,
      expectedID: addressedSpace.rootItemID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, allowEquivalentSelfEncoding: true)
    guard listed.count == 1, let folder = listed.first, folder.isFolder,
      folder.permissions?.contains("CK") == true
    else { throw WorkflowFolderError.notWritable }
    try await requireCurrent()
  }

  public func transfer(
    source: URL, length: Int64, contentType: String, credential: AccessCredential,
    client: OpenCloudClient, uploader: FileUploader,
    checkAdmission: @escaping @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void,
    willSubmit: @escaping @Sendable () -> Void, start: @escaping FileUploadStart,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws {
    let staged = try UploadSource(source, expectedLength: length)
    let expected = try Self.digest(staged, length: length, checkAdmission: checkAdmission)
    let verify: @Sendable () async throws -> Void = {
      try await verifyDestination(
        using: client, credential: credential, requireCurrent: requireCurrent)
    }
    try await verify()
    let request = try client.uploadRequest(
      to: addressedURL, in: addressedSpace, length: length, contentType: contentType,
      condition: .createOnly, credential: credential)
    let result = try await uploader.upload(
      request: request, source: staged.url, checkAdmission: checkAdmission,
      willSubmit: willSubmit, start: start,
      beforeUpload: {
        try staged.verify()
        try await verify()
      }, progress: progress)

    try await verify()
    let reader = client.scoped(to: requireCurrent, requireExactResponseURL: true)
    let item = try await uploadedItem(reader, length: length, credential: credential)
    let tag = try OpenCloudClient.strongETag(item.etag)
    guard result.etag.map({ $0.utf8.elementsEqual(tag.utf8) }) ?? true else {
      throw FileDownloadError.versionMismatch
    }
    var download = try reader.request(addressedURL, method: "GET", credential: credential)
    download.setValue(tag, forHTTPHeaderField: "If-Match")
    download.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    let readback = try await client.receiveSyncStage(
      download, expectedETag: tag, expectedLength: length, requireCurrent: requireCurrent)
    defer { try? readback.discard() }
    guard try readback.fingerprint().sha256 == expected else {
      throw FileDownloadError.versionMismatch
    }
    try readback.discard()
    try await verify()
    let current = try await uploadedItem(reader, length: length, credential: credential)
    guard current.id.utf8.elementsEqual(item.id.utf8),
      try OpenCloudClient.strongETag(current.etag).utf8.elementsEqual(tag.utf8)
    else { throw FileDownloadError.versionMismatch }
    try await requireCurrent()
  }

  private func uploadedItem(
    _ client: OpenCloudClient, length: Int64, credential: AccessCredential
  ) async throws -> CloudItem {
    let listed = try await client.listing(
      addressedURL, space: addressedSpace, children: false, expectedID: nil,
      credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true,
      completeInventory: true, allowEquivalentSelfEncoding: true)
    guard listed.count == 1, let item = listed.first, !item.isFolder, item.size == length,
      !item.url.hasDirectoryPath
    else { throw FileDownloadError.invalidResponse }
    return item
  }

  private static func digest(
    _ staged: UploadSource, length: Int64, checkAdmission: @Sendable () throws -> Void
  ) throws -> String {
    let reader = try FileHandle(forReadingFrom: staged.url)
    defer { try? reader.close() }
    var hash = SHA256()
    var remaining = length
    while remaining > 0 {
      try Task.checkCancellation()
      try checkAdmission()
      guard let bytes = try reader.read(upToCount: Int(min(remaining, 65_536))), !bytes.isEmpty
      else { throw FileUploadError.sourceChanged }
      remaining -= Int64(bytes.count)
      hash.update(data: bytes)
    }
    try staged.verify()
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func validIDPart(_ part: Substring) -> Bool {
    (1...128).contains(part.utf8.count)
      && part.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || $0 == 45 || $0 == 95
      }
  }
}
