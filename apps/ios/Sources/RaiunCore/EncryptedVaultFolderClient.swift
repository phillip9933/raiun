import Foundation

/// Explicit vault namespace changes. The live vault owner verifies the route and
/// reserves the reviewed operation before the client sends one mutation.
public struct EncryptedVaultFolderClient: Sendable {
  let account: CloudAccount
  let transport: any HTTPTransport
  let listing: EncryptedSpaceDirectoryClient

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
    listing = EncryptedSpaceDirectoryClient(account: account, transport: transport)
  }

  public func createFolder(
    _ proposal: EncryptedVaultFolderProposal, credential: AccessCredential, sessionEpoch: UUID,
    encode: @Sendable (String) async throws -> String,
    decode: @Sendable (String) async throws -> String,
    requireSession: @Sendable () async throws -> Void,
    recheckParent: @Sendable () async throws -> EncryptedDirectory,
    reserve: @Sendable () async throws -> Void
  ) async throws -> EncryptedDirectoryEntry {
    guard proposal.sessionEpoch == sessionEpoch,
      proposal.parent.lineage.count < EncryptedSpaceDirectoryClient.maximumDepth
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    try await proposal.attempt.checkUnused()
    let target = try await mutationTarget(
      proposal.name, in: proposal.parent, encode: encode, decode: decode,
      requireSession: requireSession)
    let request = try mutationRequest(target.url, method: "MKCOL", credential: credential)
    func preflight() async throws -> Set<Data> {
      let before = try await checkedChildren(
        of: proposal.parent, credential: credential, sessionEpoch: sessionEpoch,
        requireSession: requireSession, recheck: recheckParent)
      try await requireAvailable(
        target, name: proposal.name, in: before, decode: decode, requireSession: requireSession)
      guard before.count < EncryptedSpaceDirectoryClient.maximumEntries else {
        throw EncryptedVaultFolderMutationError.reviewRequired
      }
      return Set(before.map(\.id))
    }
    _ = try await preflight()
    try await proposal.attempt.consume()
    try await reserve()
    let previousIDs = try await preflight()
    // The nonce reduces ordinary collisions. The server may not enforce
    // If-None-Match or an atomic condition on the reviewed parent.
    let reply = try await submit(request, requireSession: requireSession)
    do {
      let after = try await checkedChildren(
        of: proposal.parent, credential: credential, sessionEpoch: sessionEpoch,
        requireSession: requireSession, recheck: recheckParent)
      let entry = try await createdEntry(
        at: target, name: proposal.name, in: after, decode: decode, requireSession: requireSession)
      guard let folder = entry.folder, !previousIDs.contains(entry.id), matchesReply(reply, entry),
        try await listing.children(
          of: folder, credential: credential, sessionEpoch: sessionEpoch,
          requireCompleteResponse: true, requireSession: requireSession
        ).isEmpty
      else { throw EncryptedVaultFolderMutationError.reviewRequired }
      try await requireSession()
      try Task.checkCancellation()
      return entry
    } catch {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
  }

  struct Target {
    let encoded: String
    let url: URL
  }

  func mutationTarget(
    _ name: String, in parent: EncryptedDirectory,
    encode: @Sendable (String) async throws -> String,
    decode: @Sendable (String) async throws -> String,
    requireSession: @Sendable () async throws -> Void
  ) async throws -> Target {
    try parent.scope.requireAccount(account)
    try await requireSession()
    try Task.checkCancellation()
    let encoded = try await encode(name)
    guard encoded.utf8.count <= 255,
      EncryptedSpaceDirectoryClient.isEncodedName(encoded),
      encoded.utf8.elementsEqual(encoded.lowercased().utf8),
      try await decode(encoded).utf8.elementsEqual(name.utf8)
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    let url = parent.url.appendingPathComponent(encoded, isDirectory: false)
    try parent.scope.requireResource(
      url, policy: EndpointPolicy(server: account.server), allowRoot: false)
    try await requireSession()
    try Task.checkCancellation()
    return Target(encoded: encoded, url: url)
  }

  func checkedChildren(
    of expected: EncryptedDirectory, credential: AccessCredential, sessionEpoch: UUID,
    requireSession: @Sendable () async throws -> Void,
    recheck: @Sendable () async throws -> EncryptedDirectory
  ) async throws -> [EncryptedDirectoryEntry] {
    try await requireSession()
    try Task.checkCancellation()
    let current = try await recheck()
    guard expected.sameVaultLocation(as: current) else {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
    return try await listing.children(
      of: current, credential: credential, sessionEpoch: sessionEpoch,
      requireCompleteResponse: true, requireSession: requireSession)
  }

  func requireAvailable(
    _ target: Target, name: String, in entries: [EncryptedDirectoryEntry],
    decode: @Sendable (String) async throws -> String,
    requireSession: @Sendable () async throws -> Void
  ) async throws {
    let key = FolderSyncReview.foldedName(name)
    for entry in entries {
      try Task.checkCancellation()
      try await requireSession()
      guard entry.encodedName.lowercased() != target.encoded,
        FolderSyncReview.foldedName(try await decode(entry.encodedName)) != key
      else { throw EncryptedVaultFolderMutationError.occupied }
    }
  }

  func createdEntry(
    at target: Target, name: String, in entries: [EncryptedDirectoryEntry],
    decode: @Sendable (String) async throws -> String,
    requireSession: @Sendable () async throws -> Void
  ) async throws -> EncryptedDirectoryEntry {
    guard
      let entry = entries.first(where: { $0.encodedName.utf8.elementsEqual(target.encoded.utf8) }),
      entry.listedURL.absoluteString.utf8.elementsEqual(target.url.absoluteString.utf8)
        || (entry.folder != nil
          && EncryptedRootMetadata.sameCollection(entry.listedURL, target.url))
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    try await requireAvailable(
      target, name: name, in: entries.filter { $0.id != entry.id }, decode: decode,
      requireSession: requireSession)
    return entry
  }

  func mutationRequest(
    _ url: URL, method: String, credential: AccessCredential
  ) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    if method == "MKCOL" { request.setValue("*", forHTTPHeaderField: "If-None-Match") }
    return request
  }

  func submit(
    _ request: URLRequest, requireSession: @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    try await requireSession()
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: 64 * 1_024)
      try await requireSession()
      try Task.checkCancellation()
    } catch {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
    guard let url = response.url, let requested = request.url,
      url.absoluteString.utf8.elementsEqual(requested.absoluteString.utf8),
      response.contentRange == nil, response.link == nil
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    if request.httpMethod == "MKCOL", [405, 412].contains(response.status) {
      throw EncryptedVaultFolderMutationError.occupied
    }
    guard response.status == 201, response.body.isEmpty,
      response.contentLength == nil || response.contentLength == "0"
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    return response
  }

  func matchesReply(_ response: HTTPResponse, _ entry: EncryptedDirectoryEntry) -> Bool {
    guard let reported = response.etag else { return true }
    return entry.strongETag?.utf8.elementsEqual(reported.utf8) == true
  }
}
