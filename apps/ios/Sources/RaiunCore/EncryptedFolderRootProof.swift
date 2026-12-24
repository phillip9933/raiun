import Foundation

/// A captured direct child selection. Use the current ordinary Space and parent DAV identity.
public struct EncryptedFolderLocator: Sendable {
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let parent: URL
  public let parentID: String
  public let target: URL
  public let targetID: String

  public init(
    accountID: String, server: URL, space: CloudSpace, parent: URL, parentID: String,
    target: URL, targetID: String
  ) {
    self.accountID = accountID
    self.server = server
    self.space = space
    self.parent = parent
    self.parentID = parentID
    self.target = target
    self.targetID = targetID
  }

  public func hasSameLocation(as current: Self) -> Bool {
    accountID.utf8.elementsEqual(current.accountID.utf8)
      && server.absoluteString.utf8.elementsEqual(current.server.absoluteString.utf8)
      && space.id.utf8.elementsEqual(current.space.id.utf8)
      && space.rootItemID.utf8.elementsEqual(current.space.rootItemID.utf8)
      && space.davRoot.absoluteString.utf8.elementsEqual(current.space.davRoot.absoluteString.utf8)
      && parent.absoluteString.utf8.elementsEqual(current.parent.absoluteString.utf8)
      && parentID.utf8.elementsEqual(current.parentID.utf8)
      && target.absoluteString.utf8.elementsEqual(current.target.absoluteString.utf8)
      && targetID.utf8.elementsEqual(current.targetID.utf8)
  }
}

/// Wire-validated evidence. The current vault owner must authenticate the opaque proof.
public struct EncryptedFolderRootProof: Sendable {
  public let locator: EncryptedFolderLocator
  public let opaqueProof: Data

  fileprivate init(locator: EncryptedFolderLocator, opaqueProof: Data) {
    self.locator = locator
    self.opaqueProof = opaqueProof
  }
}

/// Checks a Folder Vault under an ordinary parent. The reads do not lock the server tree.
public struct EncryptedFolderRootProofClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func fetch(for locator: EncryptedFolderLocator, credential: AccessCredential) async throws
    -> EncryptedFolderRootProof
  {
    try Task.checkCancellation()
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      [
        locator.accountID, locator.space.id, locator.space.rootItemID, locator.parentID,
        locator.targetID,
      ].allSatisfy(Self.isValidID),
      [locator.space.davRoot, locator.parent, locator.target].allSatisfy({
        $0.absoluteString.utf8.count <= 16_384
      })
    else { throw EncryptedSpaceProofError.staleLocator }

    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(locator.parent, in: locator.space.davRoot)
    // Ordinary paths refuse .vault. Only the direct target may use this suffix.
    try policy.sameOrigin(locator.target)
    guard locator.target.cloudPathSegments.count == locator.parent.cloudPathSegments.count + 1,
      EncryptedRootMetadata.sameCollection(
        locator.target.deletingLastPathComponent(), locator.parent),
      !locator.target.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw EncryptedSpaceProofError.staleLocator }

    let client = OpenCloudClient(account: account, transport: transport)
    let current = try await client.confirmOrdinaryVaultSpace(
      locator.space, credential: credential)
    try await client.checkExactOrdinaryFolder(
      locator.parent, expectedID: locator.parentID, in: current, credential: credential)

    let response = try await EncryptedRootMetadata.fetch(
      at: locator.target, credential: credential, transport: transport)
    guard let responseURL = response.url,
      EncryptedRootMetadata.sameCollection(responseURL, locator.target)
    else { throw CloudError.invalidResponse }
    let proof = try EncryptedRootMetadata.parse(
      response.body, expectedURL: locator.target, expectedID: locator.targetID, policy: policy)
    try Task.checkCancellation()
    return EncryptedFolderRootProof(locator: locator, opaqueProof: proof.opaqueProof)
  }

  private static func isValidID(_ id: String) -> Bool {
    !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && id.utf8.count <= 4_096
      && !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }
}
