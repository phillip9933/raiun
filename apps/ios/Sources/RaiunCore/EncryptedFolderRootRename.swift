import Foundation

public enum EncryptedFolderRootRenameError: Error, Equatable, Sendable {
  case unavailable, occupied, changed, outcomeUncertain
}

/// One explicit preview of a same-parent rename, bound to a captured vault.
public struct EncryptedFolderRootRename: Sendable {
  let locator: EncryptedFolderLocator
  let destination: URL

  public var originalName: String { locator.target.lastPathComponent }
  public var name: String { destination.lastPathComponent }

  public init(_ locator: EncryptedFolderLocator, name: String) throws {
    let proposal = try EncryptedRootCreationProposal(
      name: name,
      destination: .folder(
        space: locator.space, parent: locator.parent, parentID: locator.parentID))
    self.locator = locator
    destination = locator.parent.appendingPathComponent(proposal.name)
  }

  public func matches(_ current: EncryptedFolderLocator) -> Bool {
    locator.hasSameLocation(as: current)
  }
}

public struct EncryptedFolderRootRenameClient: Sendable {
  private let wire: EncryptedRootCreationClient

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    wire = EncryptedRootCreationClient(account: account, transport: transport)
  }

  /// A failed check after MOVE leaves both candidate paths for user inspection.
  public func rename(
    _ review: EncryptedFolderRootRename, verifiedProof: Data, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void,
    beforeDispatch: @escaping @Sendable () async throws -> Void
  ) async throws {
    let locator = review.locator
    let policy = try EndpointPolicy(server: wire.account.server)
    guard let token = String(data: verifiedProof, encoding: .utf8),
      EncryptedRootCreationClient.isProof(token),
      locator.accountID.utf8.elementsEqual(wire.account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(wire.account.server.absoluteString.utf8),
      locator.space.id.utf8.elementsEqual(locator.space.rootItemID.utf8),
      locator.space.davRoot.cloudPathSegments.last?.utf8.elementsEqual(locator.space.id.utf8)
        == true,
      EncryptedRootCreationClient.directoryID(locator.targetID, belongsTo: locator.space.id),
      locator.target.lastPathComponent.lowercased().hasSuffix(".vault"),
      !locator.targetID.utf8.elementsEqual(locator.parentID.utf8)
    else { throw EncryptedFolderRootRenameError.unavailable }
    try policy.vaultFolderResource(
      locator.target, in: locator.target, ordinarySpaceRoot: locator.space.davRoot)
    try policy.vaultFolderResource(
      review.destination, in: review.destination, ordinarySpaceRoot: locator.space.davRoot)
    guard
      EncryptedRootMetadata.sameCollection(
        locator.target.deletingLastPathComponent(), locator.parent)
    else { throw EncryptedFolderRootRenameError.unavailable }
    try await wire.verifyServer(credential, requireCurrent)
    let scoped = wire.cloud.scoped(to: requireCurrent, requireExactResponseURL: true)
    let original = try await checkParent(
      review, scoped: scoped, credential: credential, afterMove: false)
    let alias = try wire.davAddress(id: locator.targetID)
    let addressed = try await observation(
      at: alias, review: review, expectedProof: token, credential: credential, requireCurrent)
    let named = try await observation(
      at: original, review: review, expectedProof: token, credential: credential, requireCurrent)
    guard named.etag.utf8.elementsEqual(addressed.etag.utf8) else {
      throw EncryptedFolderRootRenameError.changed
    }
    let destination = try addressedDestination(review)
    var request = try wire.request(alias, method: "MOVE", credential: credential)
    request.setValue(destination.absoluteString, forHTTPHeaderField: "Destination")
    request.setValue("F", forHTTPHeaderField: "Overwrite")
    request.setValue("infinity", forHTTPHeaderField: "Depth")
    request.setValue(named.etag, forHTTPHeaderField: "If-Match")
    try await wire.check(requireCurrent)
    try await beforeDispatch()
    try await wire.check(requireCurrent)
    do {
      let response = try await wire.send(
        request, status: 201, limit: EncryptedRootMetadata.maximumBytes, requireCurrent)
      guard response.body.isEmpty else { throw CloudError.invalidResponse }
      let verified = try await checkParent(
        review, scoped: scoped, credential: credential, afterMove: true)
      let current = try await observation(
        at: verified, review: review, expectedProof: token, credential: credential, requireCurrent)
      let byID = try await observation(
        at: alias, review: review, expectedProof: token, credential: credential, requireCurrent)
      guard current.etag.utf8.elementsEqual(byID.etag.utf8) else {
        throw EncryptedFolderRootRenameError.changed
      }
    } catch {
      throw EncryptedFolderRootRenameError.outcomeUncertain
    }
  }

  private func addressedDestination(_ review: EncryptedFolderRootRename) throws -> URL {
    let locator = review.locator
    if EncryptedRootMetadata.sameCollection(locator.parent, locator.space.davRoot) {
      return review.destination
    }
    guard EncryptedRootCreationClient.directoryID(locator.parentID, belongsTo: locator.space.id)
    else { throw EncryptedFolderRootRenameError.unavailable }
    return try wire.davAddress(id: locator.parentID).appendingPathComponent(review.name)
  }

  private func checkParent(
    _ review: EncryptedFolderRootRename, scoped: OpenCloudClient,
    credential: AccessCredential, afterMove: Bool
  ) async throws -> URL {
    let locator = review.locator
    let space = try await scoped.confirmOrdinaryVaultSpace(locator.space, credential: credential)
    try await scoped.checkExactOrdinaryFolder(
      locator.parent, expectedID: locator.parentID, in: space, credential: credential)
    let items = try await scoped.listing(
      locator.parent, space: space, children: true, expectedID: locator.parentID,
      credential: credential, requireOrdinaryMetadata: true, requireExactSelf: true,
      completeInventory: true)
    let currentURL = afterMove ? review.destination : locator.target
    let unavailableName = afterMove ? review.originalName : review.name
    let matches = items.filter { $0.id.utf8.elementsEqual(locator.targetID.utf8) }
    guard matches.count == 1, let found = matches.first,
      found.isFolder, found.isEncryptedBoundary,
      EncryptedRootMetadata.sameCollection(found.url, currentURL)
    else { throw EncryptedFolderRootRenameError.changed }
    guard
      items.allSatisfy({
        !EncryptedRootCreationClient.namesCollide($0.url.lastPathComponent, unavailableName)
          && !EncryptedRootCreationClient.namesCollide($0.name, unavailableName)
      })
    else { throw EncryptedFolderRootRenameError.occupied }
    return currentURL
  }

  private func observation(
    at url: URL, review: EncryptedFolderRootRename, expectedProof: String,
    credential: AccessCredential, _ requireCurrent: @Sendable () async throws -> Void
  ) async throws -> EncryptedRootCreationClient.RootObservation {
    let result = try await wire.inspect(
      url, credential: credential, requireEmpty: false, requireCurrent)
    guard result.id.utf8.elementsEqual(review.locator.targetID.utf8),
      result.proof?.utf8.elementsEqual(expectedProof.utf8) == true
    else { throw EncryptedFolderRootRenameError.changed }
    return result
  }
}
