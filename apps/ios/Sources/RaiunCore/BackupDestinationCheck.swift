import CryptoKit
import Darwin
import Foundation

public enum BackupDestinationCheck: Equatable, Sendable {
  case missing
  case occupied(CloudItem)
}

public struct AutomaticBackupFolder: Equatable, Sendable {
  public let url: URL
  public let id: String

  public init(url: URL, id: String) {
    self.url = url
    self.id = id
  }
}

public struct AutomaticBackupFolderCreation: Sendable {
  let reserve: @Sendable (URL, AutomaticBackupFolder) async throws -> Void
  let confirm: @Sendable (AutomaticBackupFolder, AutomaticBackupFolder) async throws -> Void

  public init(
    reserve: @escaping @Sendable (URL, AutomaticBackupFolder) async throws -> Void,
    confirm: @escaping @Sendable (AutomaticBackupFolder, AutomaticBackupFolder) async throws -> Void
  ) {
    self.reserve = reserve
    self.confirm = confirm
  }
}

public enum AutomaticBackupParentResult: Equatable, Sendable {
  case ready(id: String, original: BackupDestinationCheck)
  case missing
  case created(AutomaticBackupFolder)
}

extension OpenCloudClient {
  private typealias VerifyBackupAncestor =
    @Sendable (URL, AutomaticBackupFolder, String?) async throws -> Void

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

  /// Require the complete existing path. A missing directory never grants an
  /// automatic run permission to create it or redirect to an ancestor.
  public func automaticBackupParent(
    destination: URL, under base: URL, expectedBaseID: String, in space: CloudSpace,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> (id: String, original: BackupDestinationCheck)? {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let checked = try await scoped.backupDestinationSnapshot(
      destination, under: base, expectedBaseID: expectedBaseID, in: space, credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    let depth = destination.cloudPathSegments.count - base.cloudPathSegments.count
    if checked.parents.count < depth, case .missing = checked.result { return nil }
    guard checked.parents.count == depth, let last = checked.parents.last,
      let id = String(data: last, encoding: .utf8), !id.isEmpty
    else { throw CloudError.preconditionRequired }
    return (id, checked.result)
  }

  /// A created directory is a stopping point. A fresh call must verify its
  /// journaled identity before it can be used as an ancestor of another backup.
  public func automaticBackupParent(
    destination: URL, under base: URL, expectedBaseID: String, in space: CloudSpace,
    credential: AccessCredential,
    verifyAncestor: @escaping @Sendable (URL, AutomaticBackupFolder, String?) async throws -> Void,
    creation: AutomaticBackupFolderCreation?,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> AutomaticBackupParentResult {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let checked = try await scoped.backupDestinationSnapshot(
      destination, under: base, expectedBaseID: expectedBaseID, in: space,
      credential: credential, verifyAncestor: verifyAncestor)
    try await requireCurrent()
    try Task.checkCancellation()
    guard let missing = checked.missingFolder else {
      guard let last = checked.parents.last, let id = String(data: last, encoding: .utf8)
      else { throw CloudError.preconditionRequired }
      return .ready(id: id, original: checked.result)
    }
    guard let creation else { return .missing }
    let child = try await scoped.createAutomaticBackupFolder(
      missing, before: checked.parents, under: base, expectedBaseID: expectedBaseID, in: space,
      credential: credential, verifyAncestor: verifyAncestor, creation: creation,
      requireCurrent: requireCurrent)
    return .created(child)
  }

  private struct MissingBackupFolder {
    let url: URL
    let parent: AutomaticBackupFolder
    let knownIDs: Set<Data>
  }

  private struct BackupDestinationSnapshot {
    let result: BackupDestinationCheck
    let parents: [Data]
    var missingFolder: MissingBackupFolder? = nil
  }

  private func createAutomaticBackupFolder(
    _ missing: MissingBackupFolder, before parents: [Data], under base: URL,
    expectedBaseID: String, in space: CloudSpace, credential: AccessCredential,
    verifyAncestor: @escaping VerifyBackupAncestor, creation: AutomaticBackupFolderCreation,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> AutomaticBackupFolder {
    let parent = missing.parent
    var mutation = try request(missing.url, method: "MKCOL", credential: credential)
    mutation.setValue("*", forHTTPHeaderField: "If-None-Match")
    try await requireCurrent()
    try Task.checkCancellation()
    // The durable receipt is written before the only mutation. Any failure
    // after this point leaves the receipt for explicit review.
    try await creation.reserve(missing.url, parent)
    do {
      let acknowledgement = try await execute(
        mutation, expected: [201], maximumResponseBytes: 65_536)
      guard acknowledgement.contentRange == nil, acknowledgement.link == nil
      else { throw CloudError.invalidResponse }
      let after = try await backupDestinationSnapshot(
        missing.url, under: base, expectedBaseID: expectedBaseID, in: space,
        credential: credential, verifyAncestor: verifyAncestor)
      guard after.parents == parents, case .occupied(let entry) = after.result,
        entry.isFolder, !entry.isEncryptedBoundary,
        !missing.knownIDs.contains(Data(entry.id.utf8)),
        !entry.id.utf8.elementsEqual(parent.id.utf8)
      else { throw CloudError.preconditionRequired }
      let entries = try await listing(
        missing.url, space: space, children: true, expectedID: entry.id, credential: credential,
        requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
      guard entries.isEmpty else { throw CloudError.preconditionRequired }
      try await requireCurrent()
      try Task.checkCancellation()
      let verified = AutomaticBackupFolder(url: missing.url, id: entry.id)
      try await creation.confirm(parent, verified)
      return verified
    } catch {
      throw VerifiedFolderCreationError.outcomeUncertain
    }
  }

  /// Graph may publish a root ID alias. Pin the actual DAV ID across a root-level write.
  private func preciseBackupCreationParent(
    _ parent: AutomaticBackupFolder, in space: CloudSpace, credential: AccessCredential
  ) async throws -> AutomaticBackupFolder {
    guard EncryptedRootMetadata.sameCollection(parent.url, space.davRoot) else { return parent }
    let items = try await listing(
      parent.url, space: space, children: false, expectedID: parent.id, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard items.count == 1, let item = items.first, item.isFolder else {
      throw CloudError.preconditionRequired
    }
    return AutomaticBackupFolder(url: parent.url, id: item.id)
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
    credential: AccessCredential, verifyAncestor: VerifyBackupAncestor? = nil
  ) async throws -> BackupDestinationSnapshot {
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
    if verifyAncestor != nil {
      parentID = try await preciseBackupCreationParent(
        AutomaticBackupFolder(url: base, id: expectedBaseID), in: space, credential: credential
      ).id
    }
    var parents = [Data(parentID.utf8)]
    var seen = Set([Data(space.rootItemID.utf8), Data(expectedBaseID.utf8), Data(parentID.utf8)])
    for (index, step) in steps.enumerated() {
      let items = try await listing(
        parent, space: space, children: true, expectedID: parentID, credential: credential,
        requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true,
        allowGraphRootAlias: verifyAncestor == nil)
      guard items.count <= 10_000 else { throw CloudError.responseTooLarge }
      let actualParent = try Self.canonicalBackupFolder(parent, id: parentID)
      let matches = items.filter { FolderSyncReview.foldedName($0.name) == step.folded }
      guard let item = matches.first else {
        guard index < steps.count - 1, let verifyAncestor else {
          return BackupDestinationSnapshot(result: .missing, parents: parents)
        }
        try await verifyAncestor(step.url, actualParent, nil)
        let missing = MissingBackupFolder(
          url: step.url, parent: actualParent, knownIDs: seen.union(items.map { Data($0.id.utf8) }))
        return BackupDestinationSnapshot(result: .missing, parents: parents, missingFolder: missing)
      }
      guard matches.count == 1, item.name.utf8.elementsEqual(step.name.utf8),
        EncryptedRootMetadata.sameCollection(item.url, step.url),
        seen.insert(Data(item.id.utf8)).inserted
      else { throw CloudError.preconditionRequired }
      guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
      if index == steps.count - 1 {
        return BackupDestinationSnapshot(result: .occupied(item), parents: parents)
      }
      guard item.isFolder else { throw CloudError.preconditionRequired }
      try await verifyAncestor?(step.url, actualParent, item.id)
      parent = step.url
      parentID = item.id
      parents.append(Data(item.id.utf8))
    }
    throw CloudError.invalidEndpoint
  }

  private static func canonicalBackupFolder(_ url: URL, id: String) throws -> AutomaticBackupFolder
  {
    let raw = url.absoluteString
    guard raw.hasSuffix("/") else { return AutomaticBackupFolder(url: url, id: id) }
    guard let canonical = URL(string: String(raw.dropLast())) else {
      throw CloudError.invalidEndpoint
    }
    return AutomaticBackupFolder(url: canonical, id: id)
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
