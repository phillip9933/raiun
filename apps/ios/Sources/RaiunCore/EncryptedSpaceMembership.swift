import Foundation

/// Only for managing the currently unlocked project. Never
/// add this handle to ordinary discovery, account persistence or file routing.
public struct EncryptedSpaceMembership: Sendable {
  public let session: UUID
  public let space: CloudSpace
  let locator: EncryptedSpaceLocator
  private let proof: Data

  public init(locator: EncryptedSpaceLocator, verifiedProof: Data, session: UUID) {
    self.session = session
    self.locator = locator
    self.proof = verifiedProof
    space = CloudSpace(
      id: locator.id, name: locator.name, davRoot: locator.advertisedRoot,
      rootItemID: locator.rootItemID, isProject: true, presentation: locator.projectPresentation)
  }

  public func matches(_ locator: EncryptedSpaceLocator, proof: Data) -> Bool {
    self.proof == proof && self.locator.accountID.utf8.elementsEqual(locator.accountID.utf8)
      && self.locator.server.absoluteString.utf8.elementsEqual(locator.server.absoluteString.utf8)
      && accepts(
        id: locator.id, root: locator.rootItemID, name: locator.name, url: locator.advertisedRoot)
  }

  func expectingName(_ name: String) -> EncryptedSpaceMembership {
    let next = EncryptedSpaceLocator(
      accountID: locator.accountID, server: locator.server, id: locator.id, name: name,
      rootItemID: locator.rootItemID, advertisedRoot: locator.advertisedRoot,
      isProject: locator.isProject)
    return EncryptedSpaceMembership(locator: next, verifiedProof: proof, session: session)
  }

  func accepts(id: String, root: String, name: String, url: URL) -> Bool {
    locator.id.utf8.elementsEqual(id.utf8) && locator.name.utf8.elementsEqual(name.utf8)
      && locator.rootItemID.utf8.elementsEqual(root.utf8)
      && locator.advertisedRoot.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
  }

  func recheck(
    _ target: CloudSpace, account: CloudAccount, credential: AccessCredential,
    transport: any HTTPTransport, requireCurrent: @Sendable () async throws -> Void
  ) async throws {
    try Task.checkCancellation()
    try await requireCurrent()
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      accepts(id: target.id, root: target.rootItemID, name: target.name, url: target.davRoot)
    else { throw EncryptedSpaceProofError.staleLocator }
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(locator.advertisedRoot)
    let response = try await EncryptedRootMetadata.fetch(
      at: locator.advertisedRoot, credential: credential, transport: transport)
    guard let url = response.url, EncryptedRootMetadata.sameCollection(url, locator.advertisedRoot),
      try EncryptedRootMetadata.parse(response.body, locator: locator, policy: policy).opaqueProof
        == proof
    else { throw EncryptedSpaceProofError.staleLocator }
    try await requireCurrent()
    try Task.checkCancellation()
  }
}
