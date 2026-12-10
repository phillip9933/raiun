import Foundation

/// A user-selected ordinary folder root for a future, explicit offline refresh.
/// The stored URL is a locator only; callers must resolve it against the current
/// account and Space before using it.
public struct OfflineFolderPin: Codable, Identifiable, Hashable, Sendable {
  public let id: UUID
  public let accountID: String
  public let spaceID: String
  public let folderID: String
  public let folderURL: URL
  public let displayName: String
  public let pinnedAt: Date

  public init(
    id: UUID = UUID(), accountID: String, spaceID: String, folderID: String,
    folderURL: URL, displayName: String, pinnedAt: Date = Date()
  ) {
    self.id = id
    self.accountID = accountID
    self.spaceID = spaceID
    self.folderID = folderID
    self.folderURL = folderURL
    self.displayName = displayName
    self.pinnedAt = pinnedAt
  }

  func validate() throws {
    guard UUID(uuidString: accountID) != nil,
      Self.validOpaqueValue(spaceID), Self.validOpaqueValue(folderID),
      displayName.utf8.count <= 4_096,
      pinnedAt.timeIntervalSince1970.isFinite,
      folderURL.absoluteString.utf8.count <= 16_384
    else { throw OfflineCatalogError.invalidRecord }
    do {
      try EndpointPolicy.validate(folderURL)
      try EndpointPolicy.validateName(displayName)
      try EndpointPolicy(server: folderURL).refuseVault(folderURL)
    } catch {
      throw OfflineCatalogError.invalidRecord
    }

    let path = folderURL.cloudPathSegments
    guard
      path.indices.contains(where: { index in
        let depth = path.count - (index + 3)
        return (1...32).contains(depth)
          && path[index].utf8.elementsEqual("dav".utf8)
          && path[index + 1].utf8.elementsEqual("spaces".utf8)
      })
    else { throw OfflineCatalogError.invalidRecord }
  }

  private static func validOpaqueValue(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && value.utf8.count <= 4_096
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  var targetKey: [Data] { [Data(spaceID.utf8), Data(folderID.utf8)] }

  static func canonicalUUID(_ value: String) -> String? {
    UUID(uuidString: value)?.uuidString.lowercased()
  }

  var locationKey: [Data] {
    let origin = [folderURL.host?.lowercased() ?? "", String(folderURL.port ?? 443)]
    return (origin + folderURL.cloudPathSegments).map { Data($0.utf8) }
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id
      && lhs.accountID.utf8.elementsEqual(rhs.accountID.utf8)
      && lhs.spaceID.utf8.elementsEqual(rhs.spaceID.utf8)
      && lhs.folderID.utf8.elementsEqual(rhs.folderID.utf8)
      && lhs.folderURL.absoluteString.utf8.elementsEqual(rhs.folderURL.absoluteString.utf8)
      && lhs.displayName.utf8.elementsEqual(rhs.displayName.utf8)
      && lhs.pinnedAt == rhs.pinnedAt
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(Data(accountID.utf8))
    hasher.combine(Data(spaceID.utf8))
    hasher.combine(Data(folderID.utf8))
    hasher.combine(Data(folderURL.absoluteString.utf8))
    hasher.combine(Data(displayName.utf8))
    hasher.combine(pinnedAt)
  }
}
