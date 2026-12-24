import Foundation

extension OpenCloudClient {
  /// Publishes a random, undisclosed new name with a single conditional PUT.
  /// Only the parent is queried before submission. A missing acknowledgement or
  /// failed readback leaves an uncertain outcome for the caller's durable receipt.
  public func uniqueBackupUpload(
    name: String, staged: StagedUploadFile, fingerprint: FolderSyncDecision.Local,
    space: CloudSpace, parent: URL, parentID: String, credential: AccessCredential,
    verifySource: @escaping @Sendable () async throws -> Void,
    beforePut: @escaping @Sendable () async throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    try Self.validateUniqueBackupName(name)
    guard let owner = UUID(uuidString: account.id), UUID(uuidString: staged.accountID) == owner,
      staged.length == fingerprint.size
    else { throw FileUploadError.invalidSource }
    let target = try childURL(name: name, parent: parent, in: space)
    try await requireCurrent()
    try await requireMissingBackupName(
      target, parent: parent, parentID: parentID, space: space, credential: credential,
      requireCurrent: requireCurrent)

    let source = try UploadSource(staged.url, expectedLength: staged.length)
    guard
      try await Self.backupStageDigest(
        staged.url, length: staged.length, requireCurrent: requireCurrent) == fingerprint.sha256
    else { throw FileUploadError.sourceChanged }
    try await verifySource()
    try await requireMissingBackupName(
      target, parent: parent, parentID: parentID, space: space, credential: credential,
      requireCurrent: requireCurrent)

    let request = try uploadRequest(
      to: target, in: space, length: staged.length, contentType: "application/octet-stream",
      condition: .createOnly, credential: credential)
    let acknowledgement = try await sendUniqueBackupPUT(
      request, source: source, beforePut: beforePut, requireCurrent: requireCurrent)
    let etag = try Self.strongETag(acknowledgement.etag)
    guard
      case .occupied(let uploaded) = try await backupDestinationCheck(
        destination: target, under: parent, expectedBaseID: parentID, in: space,
        credential: credential, requireCurrent: requireCurrent),
      uploaded.url.absoluteString.utf8.elementsEqual(target.absoluteString.utf8),
      uploaded.size == staged.length,
      uploaded.etag?.utf8.elementsEqual(etag.utf8) == true,
      let version = FolderSyncDecision.Remote(
        resourceID: uploaded.id, etag: etag, size: staged.length)
    else { throw CloudError.preconditionRequired }
    let verified = try await backupContentsMatch(
      item: uploaded, under: parent, expectedBaseID: parentID, in: space, credential: credential,
      requireCurrent: requireCurrent
    ) { length in
      length == fingerprint.size ? fingerprint.sha256 : nil
    }
    try await requireCurrent()
    try Task.checkCancellation()
    guard verified else { throw CloudError.preconditionRequired }
    return version
  }

  static func validateUniqueBackupName(_ name: String) throws {
    try OrdinaryFileCopyReader.validateName(name)
    let stem = (name as NSString).deletingPathExtension
    let hasCanonicalNonce = [name, stem].contains { candidate in
      let suffix = candidate.suffix(37)
      guard candidate.count > 37, suffix.first == "-",
        let nonce = UUID(uuidString: String(suffix.dropFirst()))
      else { return false }
      return suffix.dropFirst().utf8.elementsEqual(nonce.uuidString.lowercased().utf8)
    }
    guard hasCanonicalNonce else { throw CloudError.invalidName }
  }

  private func requireMissingBackupName(
    _ target: URL, parent: URL, parentID: String, space: CloudSpace,
    credential: AccessCredential, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard
      case .missing = try await backupDestinationCheck(
        destination: target, under: parent, expectedBaseID: parentID, in: space,
        credential: credential, requireCurrent: requireCurrent)
    else { throw FileUploadError.destinationOccupied }
  }

  private func sendUniqueBackupPUT(
    _ request: URLRequest, source: UploadSource,
    beforePut: @escaping @Sendable () async throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FileUploadResponse {
    let validated = try UploadRequest(request)
    let writer: any FileUploadTransport
    if let adapter = transport as? any FileUploadTransport {
      writer = adapter
    } else if nativeSyncTransport {
      writer = URLSessionFileUploadTransport(syncAdmission: {
        try await requireCurrent()
        try source.verify()
      })
    } else {
      throw FileUploadError.invalidRequest
    }
    let limit = 64 * 1_024
    try await requireCurrent()
    try source.verify()
    try await beforePut()
    try await requireCurrent()
    try source.verify()
    // Cancellation also reaches the single-use URLSession stream if the
    // account, network or schedule changes while the server is still writing.
    let response = try await withThrowingTaskGroup(of: FileUploadResponse.self) { group in
      group.addTask {
        try Task.checkCancellation()
        try await requireCurrent()
        return try await writer.upload(request, from: source.url, maximumResponseBytes: limit)
      }
      group.addTask {
        while true {
          try await Task.sleep(for: .milliseconds(250))
          try await requireCurrent()
        }
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else { throw CancellationError() }
      return result
    }
    try await requireCurrent()
    try source.verify()
    try validated.validate(response, maximumResponseBytes: limit)
    guard response.status == 201, response.contentRange == nil,
      response.url.absoluteString.utf8.elementsEqual(validated.destination.absoluteString.utf8)
    else { throw FileUploadError.invalidResponse }
    return response
  }
}
