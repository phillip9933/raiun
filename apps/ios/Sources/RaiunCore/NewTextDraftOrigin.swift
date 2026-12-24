import Foundation

/// Records the verified destination at creation. It grants no server access.
public struct NewTextDraftOrigin: Codable, Hashable, Sendable {
  public let accountID: String
  public let server: URL
  public let spaceID: String
  public let rootID: String
  public let rootURL: URL
  public let folderID: String
  public let folderURL: URL
  public let spaceName: String
  public let folderName: String

  /// The caller must first verify the ordinary Space and folder with the server.
  public init(account: CloudAccount, space: CloudSpace, folder: CloudItem) throws {
    guard folder.isFolder, !folder.isEncryptedBoundary else { throw TextDraftError.invalidScope }
    try self.init(
      account: account, space: space, folderID: folder.id, folderURL: folder.url,
      folderName: folder.name)
  }

  /// The caller must first verify the ordinary Space and folder with the server.
  public init(
    account: CloudAccount, space: CloudSpace, folderID: String, folderURL: URL, folderName: String
  ) throws {
    accountID = account.id
    server = account.server
    spaceID = space.id
    rootID = space.rootItemID
    rootURL = space.davRoot
    self.folderID = folderID
    self.folderURL = folderURL
    spaceName = space.name
    self.folderName = folderName
    try validate(for: account)
  }

  /// Display labels can change. Opaque location identifiers must match byte for byte.
  public func matchesLocation(_ other: Self) -> Bool {
    accountID.utf8.elementsEqual(other.accountID.utf8)
      && server.absoluteString.utf8.elementsEqual(other.server.absoluteString.utf8)
      && spaceID.utf8.elementsEqual(other.spaceID.utf8)
      && rootID.utf8.elementsEqual(other.rootID.utf8)
      && rootURL.absoluteString.utf8.elementsEqual(other.rootURL.absoluteString.utf8)
      && folderID.utf8.elementsEqual(other.folderID.utf8)
      && folderURL.absoluteString.utf8.elementsEqual(other.folderURL.absoluteString.utf8)
  }

  func validate(for account: CloudAccount) throws {
    guard UUID(uuidString: accountID) != nil,
      accountID.utf8.elementsEqual(account.id.utf8),
      server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      [spaceID, rootID, folderID].allSatisfy({ Self.valid($0, maximum: 1_024) }),
      [spaceName, folderName].allSatisfy({ Self.valid($0, maximum: 256) }),
      [server, rootURL, folderURL].allSatisfy({
        $0.baseURL == nil && $0.absoluteString.utf8.count <= 4_096
      })
    else { throw TextDraftError.invalidScope }

    do {
      try EndpointPolicy(server: server).resource(folderURL, in: rootURL)
    } catch { throw TextDraftError.invalidScope }
    let atRoot = rootURL.cloudPathSegments.count == folderURL.cloudPathSegments.count
    let sameRootID = rootID.utf8.elementsEqual(folderID.utf8)
    let repeatedRootID = EndpointPolicy.matchesRepeatedDAVSpaceRootID(
      folderID, graphRootID: rootID, rootPathComponent: rootURL.cloudPathSegments.last)
    guard atRoot == (sameRootID || repeatedRootID) else { throw TextDraftError.invalidScope }
  }

  private static func valid(_ value: String, maximum: Int) -> Bool {
    value.utf8.count <= maximum
      && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
  }
}
