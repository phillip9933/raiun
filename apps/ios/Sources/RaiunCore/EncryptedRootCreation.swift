import Foundation

public enum EncryptedRootCreationError: Error, Equatable, Sendable {
  case invalidName, unsupportedServer, occupied, outcomeUncertain
}

/// An explicit review carries the final server-visible name. A new folder gets
/// a fresh suffix to separate this operation from earlier or concurrent creates.
public struct EncryptedRootCreationProposal: Sendable {
  public enum Destination: Sendable {
    case space
    case folder(space: CloudSpace, parent: URL, parentID: String)
  }

  public let destination: Destination
  public let name: String

  public init(name: String, destination: Destination) throws {
    switch destination {
    case .space:
      self.name = try ProjectSpaceCreationClient.normalizedName(name)
    case .folder:
      var stem = name.trimmingCharacters(in: .whitespacesAndNewlines)
      if stem.lowercased().hasSuffix(".vault") { stem = String(stem.dropLast(6)) }
      let leaf = stem + "-" + UUID().uuidString.lowercased() + ".vault"
      let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
      let firstComponent = stem.split(separator: ".", omittingEmptySubsequences: false).first
      let device =
        firstComponent.map {
          $0.trimmingCharacters(in: CharacterSet(charactersIn: " .")).uppercased()
        } ?? ""
      let reserved =
        ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]
        + ["COM", "LPT"].flatMap { prefix in (1...9).map { prefix + String($0) } }
      guard !stem.isEmpty, !stem.hasSuffix("."), !stem.hasSuffix(" "),
        !stem.unicodeScalars.contains(where: { forbidden.contains($0) }),
        !reserved.contains(device), leaf.utf8.count <= 255
      else { throw EncryptedRootCreationError.invalidName }
      do { try EndpointPolicy.validateName(stem) } catch {
        throw EncryptedRootCreationError.invalidName
      }
      self.name = leaf
    }
    self.destination = destination
  }
  public func matches(_ current: Destination) -> Bool {
    switch (destination, current) {
    case (.space, .space):
      return true
    case (.folder(let proposed, let parent, let parentID), .folder(let space, let url, let id)):
      return proposed.id.utf8.elementsEqual(space.id.utf8)
        && proposed.rootItemID.utf8.elementsEqual(space.rootItemID.utf8)
        && proposed.davRoot.absoluteString.utf8.elementsEqual(space.davRoot.absoluteString.utf8)
        && parent.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
        && parentID.utf8.elementsEqual(id.utf8)
    default:
      return false
    }
  }

}

public struct EncryptedRootCreationClient: Sendable {
  typealias Admission = @Sendable () async throws -> Void
  let account: CloudAccount
  let transport: any HTTPTransport
  var cloud: OpenCloudClient { OpenCloudClient(account: account, transport: transport) }

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  /// The caller generates an authenticated Web-format proof locally before
  /// requesting a remote write. No credential, proof or vault key is persisted.
  public func create(
    _ proposal: EncryptedRootCreationProposal, proof: Data, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard let token = String(data: proof, encoding: .utf8), Self.isProof(token)
    else { throw CloudError.invalidResponse }
    try await verifyServer(credential, requireCurrent)
    switch proposal.destination {
    case .space:
      try await createSpace(
        named: proposal.name, token: token, credential: credential, requireCurrent)
    case .folder(let space, let parent, let parentID):
      try await createFolder(
        named: proposal.name, below: FolderParent(space: space, url: parent, id: parentID),
        token: token, credential: credential, requireCurrent)
    }
  }

  private struct FolderParent {
    let space: CloudSpace
    let url: URL
    let id: String
  }

  private func createFolder(
    named name: String, below parent: FolderParent, token: String,
    credential: AccessCredential, _ requireCurrent: @escaping Admission
  ) async throws {
    let policy = try EndpointPolicy(server: account.server)
    guard parent.space.id.utf8.elementsEqual(parent.space.rootItemID.utf8),
      parent.space.davRoot.cloudPathSegments.last?.utf8.elementsEqual(parent.space.id.utf8) == true
    else { throw CloudError.invalidResponse }
    let target = parent.url.appendingPathComponent(name)
    try policy.vaultFolderResource(target, in: target, ordinarySpaceRoot: parent.space.davRoot)
    let binding = try await verifyParent(parent, credential, requireCurrent)
    let before = try await folderItems(parent, credential, requireCurrent)
    guard
      before.allSatisfy({
        !Self.namesCollide($0.url.lastPathComponent, name) && !Self.namesCollide($0.name, name)
      })
    else { throw EncryptedRootCreationError.occupied }
    // Apply MKCOL to the parent resource ID. Checking a path before using it
    // would still allow a replacement parent to receive the operation.
    let addressedTarget = binding.appendingPathComponent(name)
    try policy.sameOrigin(addressedTarget)
    var request = try self.request(addressedTarget, method: "MKCOL", credential: credential)
    request.setValue("*", forHTTPHeaderField: "If-None-Match")
    try await check(requireCurrent)
    do {
      _ = try await send(
        request, status: 201, limit: EncryptedRootMetadata.maximumBytes, requireCurrent)
      _ = try await verifyParent(parent, credential, requireCurrent)
      let created = try await inspect(addressedTarget, credential: credential, requireCurrent)
      let named = try await inspect(target, credential: credential, requireCurrent)
      guard named.id.utf8.elementsEqual(created.id.utf8),
        named.etag.utf8.elementsEqual(created.etag.utf8), named.proof == nil,
        !before.contains(where: { $0.id.utf8.elementsEqual(created.id.utf8) }),
        !parent.id.utf8.elementsEqual(created.id.utf8),
        !parent.space.rootItemID.utf8.elementsEqual(created.id.utf8),
        Self.directoryID(created.id, belongsTo: parent.space.id)
      else { throw CloudError.invalidResponse }
      let alias = try davAddress(id: created.id)
      try await initialize(
        created, at: target, address: alias, token: token, credential: credential, requireCurrent)
      _ = try await verifyParent(parent, credential, requireCurrent)
    } catch {
      throw EncryptedRootCreationError.outcomeUncertain
    }
  }

  private func verifyParent(
    _ parent: FolderParent, _ credential: AccessCredential, _ requireCurrent: @escaping Admission
  ) async throws -> URL {
    try await check(requireCurrent)
    let scoped = cloud.scoped(to: requireCurrent, requireExactResponseURL: true)
    let space = try await scoped.confirmOrdinaryVaultSpace(parent.space, credential: credential)
    try await check(requireCurrent)
    try await scoped.checkExactOrdinaryFolder(
      parent.url, expectedID: parent.id, in: space, credential: credential)
    try await check(requireCurrent)
    if EncryptedRootMetadata.sameCollection(parent.url, space.davRoot) {
      return space.davRoot
    }
    guard Self.directoryID(parent.id, belongsTo: space.id) else { throw CloudError.invalidResponse }
    return try davAddress(id: parent.id)
  }

  private func folderItems(
    _ parent: FolderParent, _ credential: AccessCredential, _ requireCurrent: @escaping Admission
  ) async throws -> [CloudItem] {
    try await check(requireCurrent)
    let scoped = cloud.scoped(to: requireCurrent, requireExactResponseURL: true)
    let items = try await scoped.listing(
      parent.url, space: parent.space, children: true, expectedID: parent.id,
      credential: credential,
      requireOrdinaryMetadata: true, requireExactSelf: true, completeInventory: true)
    try await check(requireCurrent)
    return items
  }

  private func createSpace(
    named name: String, token: String, credential: AccessCredential,
    _ requireCurrent: @escaping Admission
  ) async throws {
    guard
      try await ProjectSpaceCreationClient(account: account, transport: transport)
        .checkPermission(credential: credential, requireCurrent: requireCurrent)
    else { throw ProjectSpaceCreationError.permissionDenied }
    try await check(requireCurrent)
    let scoped = cloud.scoped(to: requireCurrent, requireExactResponseURL: true)
    let ordinary = try await scoped.listSpaces(
      credential: credential, requireCurrent: requireCurrent)
    let encrypted = try await encryptedInventory(credential, requireCurrent)
    guard !ordinary.contains(where: { Self.namesCollide($0.name, name) }),
      !encrypted.contains(where: { Self.namesCollide($0.name, name) })
    else { throw EncryptedRootCreationError.occupied }
    let request = try spaceRequest(name: name, credential: credential)
    try await check(requireCurrent)
    do {
      let response = try await send(request, status: 201, limit: 256 * 1024, requireCurrent)
      let driveID = try spaceAcknowledgement(response.body, expectedName: name)
      guard !ordinary.contains(where: { $0.id.utf8.elementsEqual(driveID.utf8) }),
        !encrypted.contains(where: { $0.id.utf8.elementsEqual(driveID.utf8) })
      else { throw CloudError.invalidResponse }
      let current = try await verifyCreatedSpace(
        id: driveID, name: name, credential: credential, requireCurrent)
      let created = try await inspect(
        current.advertisedRoot, credential: credential, requireCurrent)
      guard
        created.id.utf8.elementsEqual(current.rootItemID.utf8)
          || EndpointPolicy.matchesRepeatedDAVSpaceRootID(
            created.id, graphRootID: current.rootItemID,
            rootPathComponent: current.advertisedRoot.cloudPathSegments.last)
      else { throw CloudError.invalidResponse }
      try await initialize(
        created, at: current.advertisedRoot, address: current.advertisedRoot, token: token,
        credential: credential, requireCurrent)
      _ = try await verifyCreatedSpace(
        id: driveID, name: name, credential: credential, requireCurrent)
    } catch {
      throw EncryptedRootCreationError.outcomeUncertain
    }
  }

  private func encryptedInventory(
    _ credential: AccessCredential, _ requireCurrent: @escaping Admission
  ) async throws -> [EncryptedSpaceLocator] {
    try await check(requireCurrent)
    let scoped = cloud.scoped(to: requireCurrent, requireExactResponseURL: true)
    let spaces = try await scoped.listEncryptedSpaces(credential: credential)
    try await check(requireCurrent)
    return spaces
  }

  private func verifyCreatedSpace(
    id: String, name: String, credential: AccessCredential, _ requireCurrent: @escaping Admission
  ) async throws -> EncryptedSpaceLocator {
    let spaces = try await encryptedInventory(credential, requireCurrent)
    let matches = spaces.filter { $0.id.utf8.elementsEqual(id.utf8) }
    guard matches.count == 1, let match = matches.first,
      match.name.utf8.elementsEqual(name.utf8), match.rootItemID.utf8.elementsEqual(id.utf8),
      match.advertisedRoot.cloudPathSegments.last?.utf8.elementsEqual(id.utf8) == true,
      spaces.filter({
        EncryptedRootMetadata.sameCollection($0.advertisedRoot, match.advertisedRoot)
      }).count == 1
    else { throw CloudError.invalidResponse }
    return match
  }

  func davAddress(id: String) throws -> URL {
    let result = account.server.appendingPathComponent("dav/spaces").appendingPathComponent(id)
    try EndpointPolicy(server: account.server).davRoot(result)
    return result
  }

  static func directoryID(_ id: String, belongsTo spaceID: String) -> Bool {
    let parts = id.split(separator: "!", omittingEmptySubsequences: false)
    return parts.count == 2 && parts[0].utf8.elementsEqual(spaceID.utf8)
      && (1...256).contains(parts[1].utf8.count)
      && parts[1].utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0)
          || (97...122).contains($0) || $0 == 45 || $0 == 95
      }
  }

  static func namesCollide(_ lhs: String, _ rhs: String) -> Bool {
    func key(_ name: String) -> Data {
      let compatibility = name.decomposedStringWithCompatibilityMapping
      let folded = compatibility.folding(
        options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
      return Data(folded.decomposedStringWithCompatibilityMapping.utf8)
    }
    return key(lhs) == key(rhs)
  }
}
