import Foundation

public enum FolderShortcutError: Error, Equatable, Sendable {
  case unavailable, storage
}

/// A private locator for a user-selected ordinary folder. Only the random ID
/// may leave the app. The record itself grants no browse or account admission.
public struct SavedFolderShortcut: Codable, Sendable {
  public let id: UUID
  private let version: Int
  private let accountID: String
  private let server: URL
  private let spaceID: String
  private let rootItemID: String
  private let davRoot: URL
  private let folderID: String
  private let folderURL: URL

  public init(account: CloudAccount, space: CloudSpace, folder: CloudItem) throws {
    guard folder.isFolder, !folder.isEncryptedBoundary else {
      throw FolderShortcutError.unavailable
    }
    id = UUID()
    version = 1
    accountID = account.id
    server = account.server
    spaceID = space.id
    rootItemID = space.rootItemID
    davRoot = space.davRoot
    folderID = folder.id
    folderURL = folder.url
    try requireAccount(account)
  }

  public func requireAccount(_ account: CloudAccount) throws {
    guard version == 1, UUID(uuidString: accountID) != nil,
      accountID.utf8.elementsEqual(account.id.utf8),
      server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      [spaceID, rootItemID, folderID].allSatisfy({
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && $0.utf8.count <= 4_096
          && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      }),
      [server, davRoot, folderURL].allSatisfy({ $0.absoluteString.utf8.count <= 16_384 })
    else { throw FolderShortcutError.unavailable }
    try EndpointPolicy(server: server).resource(folderURL, in: davRoot, allowRoot: false)
  }

  /// Use fresh Graph discovery and ordinary DAV listings from root to parent.
  /// A deleted, moved or replaced folder cannot be substituted by path or name.
  public func resolve(
    account: CloudAccount, credential: AccessCredential,
    transport: any HTTPTransport = URLSessionTransport()
  ) async throws -> SearchLocation {
    try requireAccount(account)
    let space = CloudSpace(id: spaceID, name: "", davRoot: davRoot, rootItemID: rootItemID)
    let locator = SearchLocator(
      accountID: accountID, space: space, resourceID: folderID, url: folderURL, name: "",
      isFolder: true)
    return try await SearchHydrator(account: account, transport: transport).resolve(
      locator, credential: credential)
  }
}
