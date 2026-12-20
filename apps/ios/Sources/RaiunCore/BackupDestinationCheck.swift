import CryptoKit
import Darwin
import Foundation

public enum BackupDestinationCheck: Equatable, Sendable {
  case missing
  case occupied(CloudItem)
}

extension OpenCloudClient {
  /// Only a complete ordinary listing can establish that a backup path is absent.
  public func backupDestinationCheck(
    destination: URL, under base: URL, expectedBaseID: String, in space: CloudSpace,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> BackupDestinationCheck {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let destination = try await scoped.backupDestinationSnapshot(
      destination, under: base, expectedBaseID: expectedBaseID, in: space, credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    return destination.result
  }

  /// Compare against a conditionally fetched file with the same identity and version.
  public func backupContentsMatch(
    item: CloudItem, under base: URL, expectedBaseID: String,
    in space: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void,
    sourceDigest: @Sendable (Int64) async throws -> String?
  ) async throws -> Bool {
    guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size, size >= 0,
      let version = FolderSyncDecision.Remote(resourceID: item.id, etag: item.etag, size: size)
    else { throw CloudError.preconditionRequired }
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let before = try await scoped.backupDestinationSnapshot(
      item.url, under: base, expectedBaseID: expectedBaseID, in: space, credential: credential)
    guard case .occupied(let current) = before.result, Self.sameBackupFile(item, current)
    else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    guard let digest = try await sourceDigest(size) else { return false }
    try await requireCurrent()
    let request = try scoped.downloadRequest(for: current, in: space, credential: credential)
    let download = try await receiveSyncStage(
      request, expectedETag: version.etag, expectedLength: size, requireCurrent: requireCurrent)
    let remoteDigest: String
    do {
      remoteDigest = try download.fingerprint().sha256
    } catch {
      try download.discard()
      throw error
    }
    try download.discard()
    try await requireCurrent()
    try Task.checkCancellation()
    // Reopen the actual Files or Photos source after the conditional download.
    // Never retain two private copies at once or trust a stale staged file.
    if remoteDigest == digest {
      guard try await sourceDigest(size) == digest else { throw FileUploadError.sourceChanged }
    }
    let after = try await scoped.backupDestinationSnapshot(
      item.url, under: base, expectedBaseID: expectedBaseID, in: space, credential: credential)
    guard after.parents == before.parents, case .occupied(let checked) = after.result,
      Self.sameBackupFile(item, checked)
    else { throw CloudError.preconditionRequired }
    let verified = try await scoped.listing(
      item.url, space: space, children: false, expectedID: item.id, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard verified.count == 1, let exact = verified.first, Self.sameBackupFile(item, exact)
    else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return remoteDigest == digest
  }

  private func backupDestinationSnapshot(
    _ destination: URL, under base: URL, expectedBaseID: String, in space: CloudSpace,
    credential: AccessCredential
  ) async throws -> (result: BackupDestinationCheck, parents: [Data]) {
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(base, in: space.davRoot)
    try policy.resource(destination, in: space.davRoot, allowRoot: false)
    let baseComponents = base.cloudPathSegments
    let destinationComponents = destination.cloudPathSegments
    guard !destination.hasDirectoryPath, destinationComponents.count > baseComponents.count,
      zip(baseComponents, destinationComponents).allSatisfy({
        $0.0.utf8.elementsEqual($0.1.utf8)
      })
    else { throw CloudError.invalidEndpoint }
    let components = destinationComponents.dropFirst(baseComponents.count)
    guard components.count <= 64, destination.absoluteString.utf8.count <= 16_384
    else { throw CloudError.invalidEndpoint }
    // Validate the whole requested spelling before trusting absence of an ancestor.
    var planned = base
    let steps = try components.map { name in
      let folded = FolderSyncReview.foldedName(name)
      for spelling in [name, folded] {
        guard spelling.utf8.count <= 255 else { throw CloudError.invalidName }
        try EndpointPolicy.validateName(spelling)
      }
      planned = try childURL(name: name, parent: planned, in: space)
      return (name: name, folded: folded, url: planned)
    }
    guard planned.absoluteString.utf8.elementsEqual(destination.absoluteString.utf8) else {
      throw CloudError.invalidEndpoint
    }
    try await verifyNewTextDraftFolder(
      base, expectedID: expectedBaseID, in: space,
      credential: credential)

    var parent = base
    var parentID = expectedBaseID
    var parents = [Data(expectedBaseID.utf8)]
    var seen = Set([Data(space.rootItemID.utf8), Data(expectedBaseID.utf8)])
    for (index, step) in steps.enumerated() {
      let items = try await listing(
        parent, space: space, children: true, expectedID: parentID, credential: credential,
        requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
      guard items.count <= 10_000 else { throw CloudError.responseTooLarge }
      let matches = items.filter { FolderSyncReview.foldedName($0.name) == step.folded }
      guard let item = matches.first else { return (.missing, parents) }
      guard matches.count == 1, item.name.utf8.elementsEqual(step.name.utf8),
        EncryptedRootMetadata.sameCollection(item.url, step.url),
        seen.insert(Data(item.id.utf8)).inserted
      else { throw CloudError.preconditionRequired }
      guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
      if index == steps.count - 1 { return (.occupied(item), parents) }
      guard item.isFolder else { throw CloudError.preconditionRequired }
      parent = step.url
      parentID = item.id
      parents.append(Data(item.id.utf8))
    }
    throw CloudError.invalidEndpoint
  }

  private static func sameBackupFile(_ expected: CloudItem, _ current: CloudItem) -> Bool {
    !current.isFolder && !current.isEncryptedBoundary && current.size == expected.size
      && current.id.utf8.elementsEqual(expected.id.utf8)
      && current.name.utf8.elementsEqual(expected.name.utf8)
      && current.url.absoluteString.utf8.elementsEqual(expected.url.absoluteString.utf8)
      && current.etag?.utf8.elementsEqual(expected.etag?.utf8 ?? "".utf8) == true
  }

  public static func backupStageDigest(
    _ url: URL, length: Int64, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> String {
    try await requireCurrent()
    let source = try UploadSource(url, expectedLength: length)
    try source.verify()
    let descriptor = Darwin.open(source.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw FileUploadError.invalidSource }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    var opened = stat()
    var named = stat()
    guard fstat(descriptor, &opened) == 0, lstat(source.url.path, &named) == 0,
      opened.st_mode & S_IFMT == S_IFREG, opened.st_dev == named.st_dev,
      opened.st_ino == named.st_ino, opened.st_size == length
    else { throw FileUploadError.sourceChanged }
    let chunkSize = 64 * 1024
    var remaining = length
    var hash = SHA256()
    while remaining > 0 {
      try await requireCurrent()
      try Task.checkCancellation()
      guard let bytes = try file.read(upToCount: Int(min(Int64(chunkSize), remaining))),
        !bytes.isEmpty
      else { throw FileUploadError.sizeMismatch }
      hash.update(data: bytes)
      remaining -= Int64(bytes.count)
    }
    guard try file.read(upToCount: 1)?.isEmpty ?? true else { throw FileUploadError.sizeMismatch }
    try source.verify()
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}
