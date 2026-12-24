import Foundation

extension EncryptedVaultFolderClient {
  /// The reviewed random name reduces destination collisions. Some servers
  /// treat the HTTP write conditions as advisory. A late source change can
  /// still leave the move unconfirmed, even with independent readback.
  public func move(
    _ proposal: EncryptedVaultMoveProposal, credential: AccessCredential, sessionEpoch: UUID,
    encode: @Sendable (String) async throws -> String,
    decode: @Sendable (String) async throws -> String,
    requireSession: @Sendable () async throws -> Void,
    recheckSource: @Sendable () async throws -> EncryptedDirectory,
    recheckDestination: @Sendable () async throws -> EncryptedDirectory,
    reserve: @Sendable () async throws -> Void
  ) async throws -> EncryptedDirectoryEntry {
    guard proposal.sessionEpoch == sessionEpoch else {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
    try await proposal.attempt.checkUnused()
    let target = try await mutationTarget(
      proposal.name, in: proposal.destination, encode: encode, decode: decode,
      requireSession: requireSession)
    let source = proposal.original.listedURL
    try proposal.source.scope.requireResource(
      source, policy: EndpointPolicy(server: account.server), allowRoot: false)
    let sourceName = try await decode(proposal.original.encodedName)
    let canonicalSource = try await encode(sourceName)
    guard proposal.original.encodedName.lowercased().utf8.elementsEqual(canonicalSource.utf8) else {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
    guard proposal.original.encodedName.lowercased() != target.encoded else {
      throw EncryptedVaultFolderMutationError.occupied
    }
    var request = try mutationRequest(source, method: "MOVE", credential: credential)
    request.setValue(target.url.absoluteString, forHTTPHeaderField: "Destination")
    request.setValue(proposal.sourceETag, forHTTPHeaderField: "If-Match")
    request.setValue("F", forHTTPHeaderField: "Overwrite")
    let sameParent = proposal.matchesDestination(proposal.source)
    func read(
      _ directory: EncryptedDirectory, _ recheck: @Sendable () async throws -> EncryptedDirectory
    ) async throws -> [EncryptedDirectoryEntry] {
      try await checkedChildren(
        of: directory, credential: credential, sessionEpoch: sessionEpoch,
        requireSession: requireSession, recheck: recheck)
    }
    func preflight() async throws {
      // Check the source last on different parents to minimize the interval
      // between its version read and submission.
      let destination = try await read(proposal.destination, recheckDestination)
      try await requireAvailable(
        target, name: proposal.name, in: destination, decode: decode, requireSession: requireSession
      )
      let sourceEntries = sameParent ? destination : try await read(proposal.source, recheckSource)
      guard sourceEntries.contains(where: proposal.matchesOriginal),
        sameParent || destination.count < EncryptedSpaceDirectoryClient.maximumEntries,
        sameParent || Set(sourceEntries.map(\.id)).isDisjoint(with: destination.map(\.id))
      else { throw EncryptedVaultFolderMutationError.reviewRequired }
    }
    try await preflight()
    try await proposal.attempt.consume()
    try await reserve()
    try await preflight()
    let reply = try await submit(request, requireSession: requireSession)
    do {
      let after = try await read(proposal.destination, recheckDestination)
      let entry = try await createdEntry(
        at: target, name: proposal.name, in: after, decode: decode, requireSession: requireSession)
      let originalParent = sameParent ? after : try await read(proposal.source, recheckSource)
      guard entry.id == proposal.original.id,
        (entry.folder != nil) == (proposal.original.folder != nil),
        entry.ciphertextBytes == proposal.original.ciphertextBytes,
        entry.strongETag?.utf8.elementsEqual(proposal.sourceETag.utf8) == true,
        matchesReply(reply, entry),
        !originalParent.contains(where: {
          $0.encodedName.lowercased() == proposal.original.encodedName.lowercased()
            || (!sameParent && $0.id == proposal.original.id)
        })
      else { throw EncryptedVaultFolderMutationError.reviewRequired }
      try await requireSession()
      try Task.checkCancellation()
      return entry
    } catch {
      throw EncryptedVaultFolderMutationError.reviewRequired
    }
  }
}
