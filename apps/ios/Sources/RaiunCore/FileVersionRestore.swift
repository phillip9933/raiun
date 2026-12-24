import Foundation

public enum FileVersionRestoreError: Error, Equatable, Sendable {
  case unsupported, staleTarget, outcomeUncertain
}

public enum FileVersionRestoreResult: Equatable, Sendable {
  case replaced, alreadyCurrent
}

/// Replaces one ordinary file with verified earlier bytes. This uses the
/// existing-file resource-ID PUT route, never the path PUT or version COPY route.
public struct FileVersionRestoreClient: Sendable {
  private let client: OpenCloudClient

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    client = OpenCloudClient(account: account, transport: transport)
  }

  public static func isEligible(
    _ version: RemoteFileVersion, item: CloudItem, space: CloudSpace, account: CloudAccount
  ) -> Bool {
    (try? target(item, in: space, account: account)) != nil
      && version.size.map { (1...PreviewFiles.maximumBytes).contains($0) } == true
      && (try? OpenCloudClient.strongETag(version.etag)) != nil
  }

  public func replace(
    with version: RemoteFileVersion, from listing: FileVersionListing,
    credential: AccessCredential, beforeWrite: @escaping @Sendable () async throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FileVersionRestoreResult {
    let item = listing.item
    let space = listing.space
    guard listing.accountID.utf8.elementsEqual(client.account.id.utf8),
      Self.isEligible(version, item: item, space: space, account: client.account),
      let sourceSize = item.size
    else { throw FileVersionRestoreError.unsupported }
    let target = try Self.target(item, in: space, account: client.account)
    let originalETag = try OpenCloudClient.strongETag(item.etag)
    let scoped = client.scoped(to: requireCurrent, requireExactResponseURL: true)
    let transfer: any FileDownloadTransport
    if let adapter = client.transport as? any FileDownloadTransport {
      transfer = adapter
    } else if client.nativeSyncTransport {
      transfer = URLSessionFileDownloadTransport()
    } else {
      throw FileVersionRestoreError.unsupported
    }

    let history = FileVersionContentClient(
      account: client.account, inventoryTransport: scoped.transport, headTransport: transfer)
    try await requireCurrent()
    let earlier = try await history.prepare(version, from: listing, credential: credential)
    let stage = try await client.receiveSyncStage(
      earlier.downloadRequest(credential: credential), expectedETag: earlier.expectedETag,
      expectedLength: earlier.expectedLength, requireCurrent: requireCurrent)
    defer { try? stage.discard() }

    let current = try await scoped.checkedDownloadRequest(
      for: item, in: space, credential: credential)
    let original = try await fingerprint(
      current, etag: originalETag, length: sourceSize, requireCurrent: requireCurrent)
    try await scoped.checkOrdinaryDocumentAppItem(item, in: space, credential: credential)
    let incoming = try stage.fingerprint()
    if original == incoming { return .alreadyCurrent }

    try await verifyAlias(
      target, etag: originalETag, length: sourceSize, credential: credential,
      transport: transfer, requireCurrent: requireCurrent)
    var request = try scoped.request(target, method: "PUT", credential: credential)
    request.setValue(originalETag, forHTTPHeaderField: "If-Match")
    request.setValue(String(stage.size), forHTTPHeaderField: "Content-Length")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    let writer = request
    let maySend: @Sendable () async throws -> Void = {
      try await requireCurrent()
      try await beforeWrite()
      try Task.checkCancellation()
    }
    try await maySend()
    let reply: HTTPResponse
    do {
      // The native delegate admits a single body and refuses redirect, credential retry
      // and body replay. Any failure from this point may follow an accepted write.
      reply = try await client.sendSyncStage(
        writer, stage: stage, expected: [200, 204], requireCurrent: maySend)
    } catch CloudError.http(412) {
      throw FileVersionRestoreError.staleTarget
    } catch {
      throw FileVersionRestoreError.outcomeUncertain
    }

    do {
      try await verifyReplacement(
        item, in: space, previousETag: originalETag, incoming: incoming,
        reply: reply, credential: credential, scoped: scoped, requireCurrent: requireCurrent)
      return .replaced
    } catch {
      throw FileVersionRestoreError.outcomeUncertain
    }
  }

  private static func target(_ item: CloudItem, in space: CloudSpace, account: CloudAccount)
    throws -> URL
  {
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(item.url, in: space.davRoot, allowRoot: false)
    let base = account.server.appendingPathComponent("dav/spaces", isDirectory: true)
    let id = item.id.split(separator: "!", omittingEmptySubsequences: false)
    guard id.count == 2 else { throw FileVersionRestoreError.unsupported }
    let (prefix, node) = (id[0], id[1])
    let storage = prefix.split(separator: "$", omittingEmptySubsequences: false)
    guard !item.isFolder, !item.isEncryptedBoundary,
      space.isPersonal == true || space.isProject == true,
      item.permissions?.contains("W") == true,
      item.size.map({ (0...PreviewFiles.maximumBytes).contains($0) }) == true,
      (try? OpenCloudClient.strongETag(item.etag)) != nil,
      storage.count == 2, storage.allSatisfy(validIDPart), validIDPart(node),
      !node.utf8.elementsEqual(storage[1].utf8),
      FileVersionsEndpoint.path(space.davRoot)
        == FileVersionsEndpoint.path(base) + [Data(prefix.utf8)]
    else { throw FileVersionRestoreError.unsupported }
    let url = base.appendingPathComponent(item.id, isDirectory: true)
    try policy.sameOrigin(url)
    guard FileVersionsEndpoint.path(url) == FileVersionsEndpoint.path(base) + [Data(item.id.utf8)]
    else { throw FileVersionRestoreError.unsupported }
    return url
  }

  private static func validIDPart(_ id: Substring) -> Bool {
    !id.isEmpty && id.utf8.count <= 128
      && id.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || $0 == 45 || $0 == 95
      }
  }

  private func verifyAlias(
    _ target: URL, etag: String, length: Int64, credential: AccessCredential,
    transport: any FileDownloadTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    var request = try client.request(target, method: "HEAD", credential: credential)
    request.setValue(etag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    try await requireCurrent()
    let admission = VersionHeadAdmission(url: target, etag: etag, length: length)
    try await transport.receive(
      request, validate: { try await admission.accept($0) },
      consume: { _ in try await admission.rejectBody() })
    try await admission.finish()
    try await requireCurrent()
  }

  private func verifyReplacement(
    _ item: CloudItem, in space: CloudSpace, previousETag: String,
    incoming: FolderSyncDecision.Local,
    reply: HTTPResponse, credential: AccessCredential, scoped: OpenCloudClient,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    let locator = SearchLocator(
      accountID: client.account.id, space: space, resourceID: item.id, url: item.url,
      name: item.name, isFolder: false)
    let hydrator = SearchHydrator(account: client.account, transport: scoped.transport)
    let current = try await hydrator.resolve(locator, credential: credential).item
    let tag = try OpenCloudClient.strongETag(current.etag)
    guard let length = current.size, length == incoming.size,
      !previousETag.utf8.elementsEqual(tag.utf8),
      reply.etag.map({ $0.utf8.elementsEqual(tag.utf8) }) ?? true
    else { throw FileVersionRestoreError.outcomeUncertain }
    let request = try scoped.downloadRequest(for: current, in: space, credential: credential)
    let readback = try await fingerprint(
      request, etag: tag, length: length, requireCurrent: requireCurrent)
    guard incoming == readback else { throw FileVersionRestoreError.outcomeUncertain }
    _ = try await scoped.checkedDownloadRequest(for: current, in: space, credential: credential)
    try await requireCurrent()
  }

  private func fingerprint(
    _ request: URLRequest, etag: String, length: Int64,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Local {
    let stage = try await client.receiveSyncStage(
      request, expectedETag: etag, expectedLength: length, requireCurrent: requireCurrent)
    defer { try? stage.discard() }
    return try stage.fingerprint()
  }
}
