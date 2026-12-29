import CryptoKit
import Foundation

extension OpenCloudClient {
  /// Restoring a deleted path can race another client's restore. HEAD and the
  /// final response cannot prove that a conditional create is atomic through
  /// publication. No current server discovery field guarantees that behavior.
  public var supportsAtomicSyncCreation: Bool { false }

  /// A manual recovery saves the reviewed bytes under a private random name.
  /// Neither the original location nor an existing cloud version is written.
  public func folderSyncRecoveryCopy(
    original: String, destination: String, stage: FolderSyncStage,
    baseline: FolderSyncDecision.Baseline, space: CloudSpace, folder: URL, folderID: String,
    credential: AccessCredential, path: FolderSyncPath,
    recheckSource: @escaping @Sendable () throws -> Void,
    reserve: @escaping @Sendable () async throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    try Self.validateFolderSyncName(original)
    try FolderSyncReview.validateCloudRecoveryDestination(destination)
    let fingerprint = try stage.fingerprint()
    guard baseline.local.providerIdentity != nil,
      fingerprint == baseline.local, fingerprint.size == baseline.local.size
    else { throw CloudError.preconditionRequired }
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let target = try await scoped.resolveFolderSyncPath(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let staged = try StagedUploadFile(
      id: UUID(), accountID: account.id, length: stage.size, url: stage.uploadURL())
    let created = try await uniqueBackupUpload(
      name: destination, staged: staged, fingerprint: fingerprint, space: space,
      parent: target.url, parentID: target.id, credential: credential,
      verifySource: { try recheckSource() },
      beforePut: {
        let items = try await scoped.folderSyncItems(
          space: space, folder: folder, folderID: folderID, credential: credential, path: path)
        let absentNames = [original, ".\(original).icloud", destination, ".\(destination).icloud"]
          .map(FolderSyncReview.foldedName)
        guard
          !items.contains(where: {
            absentNames.contains(FolderSyncReview.foldedName($0.name))
              || $0.id.utf8.elementsEqual(baseline.remote.resourceID.utf8)
          })
        else { throw CloudError.preconditionRequired }
        try recheckSource()
        try await reserve()
      }, requireCurrent: requireCurrent)
    guard !created.resourceID.utf8.elementsEqual(baseline.remote.resourceID.utf8) else {
      throw CloudError.preconditionRequired
    }
    let verified = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let item = try Self.folderSyncItem(named: destination, in: verified)
    _ = try Self.requireFolderSyncVersion(created, of: item)
    try await requireCurrent()
    try recheckSource()
    return created
  }

  /// The complete Depth 1 inventory can prove absence. A display listing cannot.
  public func folderSyncInventory(
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncReview.Inventory<FolderSyncDecision.Remote> {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let items = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let entries = items.map { item in
      let observation: FolderSyncDecision.Observation<FolderSyncDecision.Remote>
      if item.isEncryptedBoundary || FolderSyncReview.foldedName(item.name).hasPrefix(".") {
        observation = .unverified
      } else if item.isFolder {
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
    path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Data {
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let items = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let item = try Self.folderSyncItem(named: name, in: items)
    _ = try Self.requireFolderSyncVersion(expected, of: item)
    let bytes = try await scoped.readFolderSyncItem(
      item, version: expected, space: space, folder: folder, folderID: folderID,
      credential: credential, path: path)
    try await requireCurrent()
    try Task.checkCancellation()
    return bytes
  }

  /// Downloads the exact reviewed file into private staging before returning it.
  public func folderSyncDownloadStage(
    name: String, expected: FolderSyncDecision.Remote, space: CloudSpace, folder: URL,
    folderID: String, credential: AccessCredential,
    path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncStage {
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let items = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let item = try Self.folderSyncItem(named: name, in: items)
    let stage = try await readFolderSyncStage(
      item, version: expected, space: space, folder: folder, folderID: folderID,
      credential: credential, path: path, scoped: scoped, requireCurrent: requireCurrent)
    try await requireCurrent()
    try Task.checkCancellation()
    return stage
  }

  /// Only for comparing a reviewed page. Share one discovery listing, but
  /// keep each conditional GET, post-read identity check and device reread.
  /// The caller revalidates the full page again before writing any receipts.
  public func folderSyncMatches(
    _ selected: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>],
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath, requireCurrent: @escaping @Sendable () async throws -> Void,
    readLocal: @Sendable (String, FolderSyncDecision.Local) throws -> Data
  ) async throws -> [FolderSyncReview.Entry<FolderSyncDecision.Baseline>] {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let candidates = try await scoped.folderSyncMatchCandidates(
      selected, space: space, folder: folder, folderID: folderID, credential: credential, path: path
    )
    var equal: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>] = []
    for (row, item) in zip(selected, candidates) {
      try await requireCurrent()
      let bytes = try await scoped.readFolderSyncItem(
        item, version: row.value.remote, space: space, folder: folder, folderID: folderID,
        credential: credential, path: path)
      try await requireCurrent()
      let local = try readLocal(row.name, row.value.local)
      if local == bytes { equal.append(row) }
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return equal
  }

  /// Compares a reviewed page without materializing file contents in memory.
  public func folderSyncMatchStages(
    _ selected: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>],
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath, requireCurrent: @escaping @Sendable () async throws -> Void,
    verifyLocal: @Sendable (String, FolderSyncDecision.Local) throws -> Void
  ) async throws -> [FolderSyncReview.Entry<FolderSyncDecision.Baseline>] {
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let candidates = try await scoped.folderSyncMatchCandidates(
      selected, space: space, folder: folder, folderID: folderID, credential: credential, path: path
    )
    var equal: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>] = []
    for (row, item) in zip(selected, candidates) {
      try await requireCurrent()
      let stage = try await readFolderSyncStage(
        item, version: row.value.remote, space: space, folder: folder, folderID: folderID,
        credential: credential, path: path, scoped: scoped, requireCurrent: requireCurrent)
      try await requireCurrent()
      let fingerprint = try stage.fingerprint()
      try stage.discard()
      try await requireCurrent()
      try verifyLocal(row.name, row.value.local)
      if row.value.local == fingerprint { equal.append(row) }
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return equal
  }

  private func folderSyncMatchCandidates(
    _ selected: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>],
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath
  ) async throws -> [CloudItem] {
    guard (1...8).contains(selected.count),
      Set(selected.map { FolderSyncReview.foldedName($0.name) }).count == selected.count,
      Set(selected.map { Data($0.value.remote.resourceID.utf8) }).count == selected.count
    else { throw CloudError.preconditionRequired }
    for row in selected { try Self.validateFolderSyncName(row.name) }
    let items = try await folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    return try selected.map { row in
      let item = try Self.folderSyncItem(named: row.name, in: items)
      _ = try Self.requireFolderSyncVersion(row.value.remote, of: item)
      return item
    }
  }

  /// The vault export path must not materialize decrypted bytes in a named sync stage.
  public enum UploadBuffering: Sendable {
    case standard, memoryOnly

    func usesStage(native: Bool) -> Bool { self == .standard && native }
  }

  /// Sends one conditional create. If a later check fails, the caller must review again.
  /// The deployment must enforce If-None-Match for the entire PUT operation.
  public func folderSyncUpload(
    name: String, bytes: Data, buffering: UploadBuffering = .standard,
    space: CloudSpace, folder: URL, folderID: String,
    credential: AccessCredential, path: FolderSyncPath = .init(),
    recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    guard bytes.count <= FolderSyncReview.maximumFileBytes else {
      throw CloudError.responseTooLarge
    }
    return try await writeFolderSyncFile(
      name: name, content: .bytes(bytes, buffering), space: space, folder: folder,
      folderID: folderID,
      credential: credential, path: path, recheckSource: recheckSource,
      requireCurrent: requireCurrent)
  }

  /// Sends one conditional create from an admitted private stage.
  public func folderSyncUpload(
    name: String, stage: FolderSyncStage, space: CloudSpace, folder: URL, folderID: String,
    credential: AccessCredential, path: FolderSyncPath = .init(),
    deadline: ContinuousClock.Instant? = nil, recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    try await writeFolderSyncFile(
      name: name, content: .stage(stage, deadline: deadline), space: space, folder: folder,
      folderID: folderID,
      credential: credential, path: path, recheckSource: recheckSource,
      requireCurrent: requireCurrent)
  }

  private func writeFolderSyncFile(
    name: String, content: FolderSyncContent, space: CloudSpace, folder: URL, folderID: String,
    credential: AccessCredential, path: FolderSyncPath,
    recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let target = try await scoped.resolveFolderSyncPath(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let destination = try scoped.childURL(name: name, parent: target.url, in: space)
    let before = try await scoped.listFolderSyncItems(
      space: space, folder: target.url, folderID: target.id, credential: credential)
    let folded = FolderSyncReview.foldedName(name)
    guard !before.contains(where: { FolderSyncReview.foldedName($0.name) == folded }) else {
      throw FileUploadError.destinationOccupied
    }
    var head = try scoped.request(destination, method: "HEAD", credential: credential)
    head.setValue("no-store, no-cache", forHTTPHeaderField: "Cache-Control")
    let absent = try await scoped.execute(head, expected: [404], maximumResponseBytes: 1)
    guard absent.body.isEmpty, absent.contentRange == nil else { throw CloudError.invalidResponse }

    if !path.steps.isEmpty {
      let current = try await scoped.folderSyncItems(
        space: space, folder: folder, folderID: folderID, credential: credential, path: path)
      guard !current.contains(where: { FolderSyncReview.foldedName($0.name) == folded }) else {
        throw FileUploadError.destinationOccupied
      }
    }

    // The provider may have changed while the server was being checked.
    try await requireCurrent()
    try recheckSource()
    try await requireCurrent()
    let put = try scoped.uploadRequest(
      to: destination, in: space, length: content.size,
      contentType: "application/octet-stream",
      condition: .createOnly, credential: credential)
    // HTTP 200/204 cannot distinguish create from overwrite on an unverified server.
    let created = try await writeFolderSyncContent(
      put, content: content, expected: [201], scoped: scoped, requireCurrent: requireCurrent)
    guard created.contentRange == nil else { throw CloudError.invalidResponse }
    let after = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let item = try Self.folderSyncItem(named: name, in: after)
    guard let version = Self.folderSyncVersion(item), item.size == content.size,
      created.etag.map({ $0.utf8.elementsEqual(version.etag.utf8) }) ?? true
    else { throw CloudError.preconditionRequired }
    let returned = try await readFolderSyncContent(
      item, version: version, space: space, folder: folder, folderID: folderID,
      credential: credential, path: path, streaming: content.isStaged, scoped: scoped,
      requireCurrent: requireCurrent)
    let matched = try returned.hasSameContent(as: content)
    try returned.discardStage()
    guard matched else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return version
  }

  /// Sends one reviewed replacement. An uncertain result requires a new comparison.
  public func folderSyncUploadEdit(
    name: String, bytes: Data, previous: FolderSyncDecision.Baseline, space: CloudSpace,
    folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath = .init(),
    recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    guard bytes.count <= FolderSyncReview.maximumFileBytes else {
      throw CloudError.responseTooLarge
    }
    return try await replaceFolderSyncFile(
      name: name, content: .bytes(bytes), previous: previous, space: space, folder: folder,
      folderID: folderID, credential: credential, path: path, recheckSource: recheckSource,
      requireCurrent: requireCurrent)
  }

  /// Sends one reviewed replacement from an admitted private stage.
  public func folderSyncUploadEdit(
    name: String, stage: FolderSyncStage, previous: FolderSyncDecision.Baseline, space: CloudSpace,
    folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath = .init(),
    deadline: ContinuousClock.Instant? = nil, recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    try await replaceFolderSyncFile(
      name: name, content: .stage(stage, deadline: deadline), previous: previous, space: space,
      folder: folder,
      folderID: folderID, credential: credential, path: path, recheckSource: recheckSource,
      requireCurrent: requireCurrent)
  }

  private func replaceFolderSyncFile(
    name: String, content: FolderSyncContent, previous: FolderSyncDecision.Baseline,
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath, recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let before = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let original = try Self.folderSyncItem(named: name, in: before)
    _ = try Self.requireFolderSyncVersion(previous.remote, of: original)
    let originalContent = try await readFolderSyncContent(
      original, version: previous.remote, space: space, folder: folder, folderID: folderID,
      credential: credential, path: path, streaming: content.isStaged, scoped: scoped,
      requireCurrent: requireCurrent)
    let originalDigest = try originalContent.digest()
    let alreadyUploaded: Bool
    if content.isStaged {
      alreadyUploaded =
        try originalContent.size == content.size
        && originalDigest == content.digest()
    } else {
      alreadyUploaded = try originalContent.hasSameContent(as: content)
    }
    try originalContent.discardStage()
    guard originalDigest == previous.local.sha256, !alreadyUploaded else {
      throw CloudError.preconditionRequired
    }

    // The provider may have changed while the server was being checked.
    try await requireCurrent()
    try recheckSource()
    try await requireCurrent()
    let put = try scoped.uploadRequest(
      to: original.url, in: space, length: content.size,
      contentType: original.listedContentType ?? "application/octet-stream",
      condition: .replace(expectedETag: previous.remote.etag), credential: credential)
    let replaced = try await writeFolderSyncContent(
      put, content: content, expected: [200, 204], scoped: scoped, requireCurrent: requireCurrent)
    guard replaced.contentRange == nil else { throw CloudError.invalidResponse }
    let after = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let current = try Self.folderSyncItem(named: name, in: after)
    guard let version = Self.folderSyncVersion(current),
      version.resourceID.utf8.elementsEqual(previous.remote.resourceID.utf8),
      version != previous.remote, current.size == content.size,
      current.url.absoluteString.utf8.elementsEqual(original.url.absoluteString.utf8),
      replaced.etag.map({ $0.utf8.elementsEqual(version.etag.utf8) }) ?? true
    else { throw CloudError.preconditionRequired }
    let returned = try await readFolderSyncContent(
      current, version: version, space: space, folder: folder, folderID: folderID,
      credential: credential, path: path, streaming: content.isStaged, scoped: scoped,
      requireCurrent: requireCurrent)
    let matched = try returned.hasSameContent(as: content)
    try returned.discardStage()
    guard matched else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return version
  }
}

extension OpenCloudClient {
  /// Creates one empty ordinary folder. A failed verification requires a fresh comparison.
  public func folderSyncCreateEmptyFolder(
    name: String, space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath, recheckSource: @Sendable () throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> String {
    guard FolderSyncReview.validLocalEditName(name) else { throw CloudError.invalidName }
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let parent = try await scoped.resolveFolderSyncPath(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let destination = try scoped.childURL(name: name, parent: parent.url, in: space)
    let before = try await scoped.listFolderSyncItems(
      space: space, folder: parent.url, folderID: parent.id, credential: credential)
    let folded = FolderSyncReview.foldedName(name)
    let placeholder = FolderSyncReview.foldedName(".\(name).icloud")
    guard
      !before.contains(where: {
        let candidate = FolderSyncReview.foldedName($0.name)
        return candidate == folded || candidate == placeholder
      })
    else { throw FileUploadError.destinationOccupied }
    let previousIDs = Set(
      ([space.rootItemID, folderID] + path.steps.map(\.remoteID) + before.map(\.id))
        .map { Data($0.utf8) })

    var mutation = try scoped.request(destination, method: "MKCOL", credential: credential)
    mutation.setValue("*", forHTTPHeaderField: "If-None-Match")
    try await requireCurrent()
    try Task.checkCancellation()
    try recheckSource()
    // The server cannot atomically bind MKCOL to the parent's ID. Recheck the full path.
    let acknowledgement = try await scoped.execute(
      mutation, expected: [201], maximumResponseBytes: 64 * 1_024)
    guard acknowledgement.contentRange == nil else { throw CloudError.invalidResponse }

    let after = try await scoped.folderSyncItems(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let created = try Self.folderSyncItem(named: name, in: after)
    guard created.isFolder, !created.isEncryptedBoundary,
      !previousIDs.contains(Data(created.id.utf8)),
      !after.contains(where: { FolderSyncReview.foldedName($0.name) == placeholder }),
      EncryptedRootMetadata.sameCollection(created.url, destination)
    else { throw CloudError.preconditionRequired }
    let children = try await scoped.listFolderSyncItems(
      space: space, folder: destination, folderID: created.id, credential: credential)
    guard children.isEmpty else { throw CloudError.preconditionRequired }
    try await requireCurrent()
    try Task.checkCancellation()
    return created.id
  }

  public func folderSyncChildID(
    name: String, space: CloudSpace, folder: URL, folderID: String,
    credential: AccessCredential, path: FolderSyncPath,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> String {
    try Self.validateFolderSyncName(name)
    let scoped = scoped(to: requireCurrent, requireExactResponseURL: true)
    let target = try await scoped.resolveFolderSyncPath(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    let child = try await scoped.folderSyncChild(
      named: name, space: space, parent: target.url, parentID: target.id, credential: credential)
    let ancestorIDs = [space.rootItemID, folderID] + path.steps.map(\.remoteID)
    guard !ancestorIDs.contains(where: { $0.utf8.elementsEqual(child.id.utf8) }) else {
      throw CloudError.preconditionRequired
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return child.id
  }

  private func resolveFolderSyncPath(
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath
  ) async throws -> (url: URL, id: String) {
    for step in path.steps {
      try Self.validateFolderSyncName(step.name)
    }
    try await verifyNewTextDraftFolder(
      folder, expectedID: folderID, in: space, credential: credential)
    var target = (url: folder, id: folderID)
    var seenIDs: Set<Data> = [Data(folderID.utf8), Data(space.rootItemID.utf8)]
    for step in path.steps {
      let child = try await folderSyncChild(
        named: step.name, space: space, parent: target.url, parentID: target.id,
        credential: credential)
      guard child.id.utf8.elementsEqual(step.remoteID.utf8),
        seenIDs.insert(Data(child.id.utf8)).inserted
      else { throw CloudError.preconditionRequired }
      target = child
    }
    return target
  }

  private func folderSyncChild(
    named name: String, space: CloudSpace, parent: URL, parentID: String,
    credential: AccessCredential
  ) async throws -> (url: URL, id: String) {
    let expected = try childURL(name: name, parent: parent, in: space)
    let items = try await listFolderSyncItems(
      space: space, folder: parent, folderID: parentID, credential: credential)
    let child = try Self.folderSyncItem(named: name, in: items)
    let placeholder = FolderSyncReview.foldedName(".\(name).icloud")
    guard child.isFolder, !child.isEncryptedBoundary,
      !items.contains(where: { FolderSyncReview.foldedName($0.name) == placeholder }),
      EncryptedRootMetadata.sameCollection(child.url, expected)
    else { throw CloudError.preconditionRequired }
    return (expected, child.id)
  }

  private func folderSyncItems(
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath
  ) async throws -> [CloudItem] {
    let target = try await resolveFolderSyncPath(
      space: space, folder: folder, folderID: folderID, credential: credential, path: path)
    return try await listFolderSyncItems(
      space: space, folder: target.url, folderID: target.id, credential: credential)
  }

  private func listFolderSyncItems(
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential
  ) async throws -> [CloudItem] {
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

  private func readFolderSyncContent(
    _ item: CloudItem, version: FolderSyncDecision.Remote, space: CloudSpace, folder: URL,
    folderID: String, credential: AccessCredential, path: FolderSyncPath, streaming: Bool,
    scoped: OpenCloudClient, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncContent {
    if streaming {
      return .stage(
        try await readFolderSyncStage(
          item, version: version, space: space, folder: folder, folderID: folderID,
          credential: credential, path: path, scoped: scoped, requireCurrent: requireCurrent))
    }
    return .bytes(
      try await scoped.readFolderSyncItem(
        item, version: version, space: space, folder: folder, folderID: folderID,
        credential: credential, path: path))
  }

  private func writeFolderSyncContent(
    _ request: URLRequest, content: FolderSyncContent, expected: Set<Int>,
    scoped: OpenCloudClient, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    switch content {
    case .bytes(let bytes, let buffering):
      if buffering.usesStage(native: nativeSyncTransport) {
        let stage = try FolderSyncStage(expectedSize: Int64(bytes.count))
        defer { try? stage.discard() }
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
          let end = min(offset + 65_536, bytes.endIndex)
          try stage.append(bytes.subdata(in: offset..<end))
          offset = end
        }
        try stage.seal()
        return try await sendSyncStage(
          request, stage: stage, expected: expected, requireCurrent: requireCurrent)
      }
      var put = request
      put.httpBody = bytes
      return try await scoped.execute(put, expected: expected, maximumResponseBytes: 64 * 1_024)
    case .stage(let stage, let deadline):
      return try await sendSyncStage(
        request, stage: stage, expected: expected, deadline: deadline,
        requireCurrent: requireCurrent)
    }
  }

  private func readFolderSyncStage(
    _ item: CloudItem, version: FolderSyncDecision.Remote, space: CloudSpace, folder: URL,
    folderID: String, credential: AccessCredential, path: FolderSyncPath, scoped: OpenCloudClient,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncStage {
    let size = try Self.requireFolderSyncVersion(version, of: item)
    let request = try scoped.downloadRequest(for: item, in: space, credential: credential)
    guard let source = request.url else { throw FileDownloadError.invalidRequest }
    let stage = try await receiveSyncStage(
      request, expectedETag: version.etag, expectedLength: size, requireCurrent: requireCurrent)
    do {
      try await scoped.verifyFolderSyncRead(
        item, source: source, size: size, version: version, space: space, folder: folder,
        folderID: folderID, credential: credential, path: path)
      return stage
    } catch {
      try stage.discard()
      throw error
    }
  }

  private func readFolderSyncItem(
    _ item: CloudItem, version: FolderSyncDecision.Remote, space: CloudSpace, folder: URL,
    folderID: String, credential: AccessCredential, path: FolderSyncPath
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

    try await verifyFolderSyncRead(
      item, source: source, size: size, version: version, space: space, folder: folder,
      folderID: folderID, credential: credential, path: path)
    return response.body
  }

  private func verifyFolderSyncRead(
    _ item: CloudItem, source: URL, size: Int64, version: FolderSyncDecision.Remote,
    space: CloudSpace, folder: URL, folderID: String, credential: AccessCredential,
    path: FolderSyncPath
  ) async throws {
    // An ETag belongs to a representation. The parent and file IDs establish the binding.
    if path.steps.isEmpty {
      try await verifyNewTextDraftFolder(
        folder, expectedID: folderID, in: space, credential: credential)
    } else {
      let items = try await folderSyncItems(
        space: space, folder: folder, folderID: folderID, credential: credential, path: path)
      let checked = try Self.folderSyncItem(named: item.name, in: items)
      guard checked.url.absoluteString.utf8.elementsEqual(source.absoluteString.utf8),
        checked.size == size, Self.folderSyncVersion(checked) == version
      else { throw CloudError.preconditionRequired }
    }
    let current = try await listing(
      source, space: space, children: false, expectedID: version.resourceID, credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    guard current.count == 1, let verified = current.first, verified.size == size,
      Self.folderSyncVersion(verified) == version
    else { throw CloudError.preconditionRequired }
    try Task.checkCancellation()
  }

  private static func folderSyncItem(named name: String, in items: [CloudItem]) throws -> CloudItem
  {
    let folded = FolderSyncReview.foldedName(name)
    let matches = items.filter { FolderSyncReview.foldedName($0.name) == folded }
    guard matches.count == 1, let item = matches.first, item.name.utf8.elementsEqual(name.utf8),
      items.filter({ $0.id.utf8.elementsEqual(item.id.utf8) }).count == 1
    else { throw CloudError.preconditionRequired }
    return item
  }

  private static func folderSyncVersion(_ item: CloudItem) -> FolderSyncDecision.Remote? {
    guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size, size >= 0 else {
      return nil
    }
    return FolderSyncDecision.Remote(resourceID: item.id, etag: item.etag, size: size)
  }

  private static func requireFolderSyncVersion(
    _ version: FolderSyncDecision.Remote, of item: CloudItem
  ) throws -> Int64 {
    guard let current = folderSyncVersion(item), current == version, let size = current.size,
      version.size.map({ $0 == size }) ?? true
    else { throw CloudError.preconditionRequired }
    return size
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

private enum FolderSyncContent: Sendable {
  case bytes(Data, OpenCloudClient.UploadBuffering = .standard)
  case stage(FolderSyncStage, deadline: ContinuousClock.Instant? = nil)

  var size: Int64 {
    switch self {
    case .bytes(let bytes, _): Int64(bytes.count)
    case .stage(let stage, _): stage.size
    }
  }

  var isStaged: Bool {
    if case .stage = self { return true }
    return false
  }

  func digest() throws -> String {
    switch self {
    case .bytes(let bytes, _): SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    case .stage(let stage, _): try stage.fingerprint().sha256
    }
  }

  func hasSameContent(as other: Self) throws -> Bool {
    if case .bytes(let bytes, _) = self, case .bytes(let otherBytes, _) = other {
      return bytes == otherBytes
    }
    return try size == other.size && digest() == other.digest()
  }

  func discardStage() throws {
    if case .stage(let stage, _) = self { try stage.discard() }
  }
}
