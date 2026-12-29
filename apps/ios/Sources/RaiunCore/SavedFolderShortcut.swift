import Foundation

public enum FolderShortcutError: Error, Equatable, Sendable {
  case unavailable, storage, limitReached
}

/// A private locator for a user-selected ordinary file or folder. The record itself
/// grants no browse or account admission.
public struct SavedShortcut: Codable, Identifiable, Sendable {
  public private(set) var id: UUID
  private let version: Int
  private let accountID: String
  private let server: URL
  private let spaceID: String
  private let rootItemID: String
  private let davRoot: URL
  private let itemID: String
  private let itemURL: URL
  private let itemLabel: String?
  public let spaceLabel: String?

  private enum CodingKeys: String, CodingKey {
    case id, version, accountID, server, spaceID, rootItemID, davRoot, spaceLabel
    case itemID = "folderID"
    case itemURL = "folderURL"
    case itemLabel = "folderLabel"
  }

  /// Version 1 records are ordinary folders. Version 2 records are ordinary files.
  public var isFolder: Bool { version == 1 }

  public var displayName: String { itemLabel ?? itemURL.lastPathComponent }

  public var parentPath: String {
    let components = itemURL.cloudPathSegments.dropFirst(davRoot.cloudPathSegments.count)
    return components.dropLast().joined(separator: " / ")
  }

  public init(account: CloudAccount, space: CloudSpace, item: CloudItem) throws {
    guard !item.isEncryptedBoundary else {
      throw FolderShortcutError.unavailable
    }
    id = UUID()
    version = item.isFolder ? 1 : 2
    accountID = account.id
    server = account.server
    spaceID = space.id
    rootItemID = space.rootItemID
    davRoot = space.davRoot
    itemID = item.id
    itemURL = item.url
    itemLabel = Self.displayLabel(item.name)
    spaceLabel = Self.displayLabel(space.name)
    try requireAccount(account)
  }

  public func matchesItem(_ other: Self) -> Bool {
    isFolder == other.isFolder && accountID.utf8.elementsEqual(other.accountID.utf8)
      && server.absoluteString.utf8.elementsEqual(other.server.absoluteString.utf8)
      && spaceID.utf8.elementsEqual(other.spaceID.utf8)
      && rootItemID.utf8.elementsEqual(other.rootItemID.utf8)
      && davRoot.absoluteString.utf8.elementsEqual(other.davRoot.absoluteString.utf8)
      && itemID.utf8.elementsEqual(other.itemID.utf8)
      && itemURL.absoluteString.utf8.elementsEqual(other.itemURL.absoluteString.utf8)
  }

  /// Refresh shelf metadata for the same item without invalidating its shortcut code.
  public func retainingCode(from previous: Self) throws -> Self {
    guard matchesItem(previous) else { throw FolderShortcutError.unavailable }
    var updated = self
    updated.id = previous.id
    return updated
  }

  public func requireAccount(_ account: CloudAccount) throws {
    guard (1...2).contains(version), UUID(uuidString: accountID) != nil,
      accountID.utf8.elementsEqual(account.id.utf8),
      server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      [spaceID, rootItemID, itemID].allSatisfy({
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && $0.utf8.count <= 4_096
          && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      }),
      [server, davRoot, itemURL].allSatisfy({ $0.absoluteString.utf8.count <= 16_384 }),
      [itemLabel, spaceLabel].compactMap({ $0 }).allSatisfy({ Self.displayLabel($0) != nil })
    else { throw FolderShortcutError.unavailable }
    try EndpointPolicy(server: server).resource(itemURL, in: davRoot, allowRoot: false)
  }

  private static func displayLabel(_ label: String) -> String? {
    guard !label.isEmpty, label.utf8.count <= 1_024,
      !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return label
  }

  /// Use fresh Graph discovery and ordinary DAV listings from root to parent.
  /// A deleted, moved or replaced item cannot be substituted by path or name.
  public func resolve(
    account: CloudAccount, credential: AccessCredential,
    transport: any HTTPTransport = URLSessionTransport()
  ) async throws -> SearchLocation {
    try requireAccount(account)
    let space = CloudSpace(id: spaceID, name: "", davRoot: davRoot, rootItemID: rootItemID)
    let locator = SearchLocator(
      accountID: accountID, space: space, resourceID: itemID, url: itemURL, name: "",
      isFolder: isFolder)
    return try await SearchHydrator(account: account, transport: transport).resolve(
      locator, credential: credential)
  }
}
