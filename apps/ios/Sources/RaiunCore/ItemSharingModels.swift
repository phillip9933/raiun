import Foundation

/// Advertisement and link policy, not the current user's authority to share.
public struct ItemSharingCapabilities: Equatable, Sendable {
  public let sharingEnabled: Bool
  public let publicLinksEnabled: Bool
  public let guestInvitationsEnabled: Bool
  public let publicLinkPasswordSupported: Bool
  public let publicLinkPasswordEnforced: Bool
  public let publicLinkExpirationSupported: Bool
  public let publicLinkExpirationEnforced: Bool
  public let publicLinkExpirationDays: Int?
}

public enum ItemShareKind: Equatable, Sendable {
  case user, group, publicLink
  case unsupported(Int)
}

/// Different resource IDs may describe inherited or other server-side shares.
/// Their relationship is not inferred from a display path or resource name.
public enum ItemShareAssociation: Equatable, Sendable {
  case inspectedResource, otherResource, unspecified
}

/// Recognized bits describe server metadata, never permission to perform an action.
public enum ItemSharePermissions: Equatable, Sendable {
  case recognizedBits(Int)
  case unsupportedBits(Int)
  case unspecified
}

/// Read-only OCS metadata. Public URLs, tokens and passwords are deliberately absent.
/// Unsupported types/bits and shares on other resources remain visible to callers.
public struct ItemShareRow: Sendable {
  public let id: String
  /// Use this byte-exact value for UI row identity; opaque IDs are not linguistic text.
  public var key: Data { Data(id.utf8) }
  public let kind: ItemShareKind
  public let resourceID: String?
  public let association: ItemShareAssociation
  public let path: String?
  public let recipientID: String?
  public let displayName: String?
  public let additionalInfo: String?
  public let permissions: ItemSharePermissions
  public let label: String?
  /// Bounded server text, without interpreting an unknown format as no expiry.
  public let expiration: String?
  public let isFolder: Bool?
  // OCS can represent legacy guest accounts as user shares. Keep the extra
  // evidence for permission edits without changing how other actions list rows.
  var hasOrdinaryRecipient = false
}

/// One live, bounded inspection. This is not an effective-permissions inventory,
/// persisted authority, or a grant to modify any returned share.
public struct ItemSharingInspection: Sendable {
  public let accountID: String
  public let server: URL
  public let item: CloudItem
  public let space: CloudSpace
  public let capabilities: ItemSharingCapabilities
  public let rows: [ItemShareRow]
}

/// Display metadata for one row in a server-returned account snapshot.
public struct AccountShareInventoryRow: Identifiable, Sendable {
  /// A local identity for this snapshot. Server identifiers stay behind the core API.
  public let id: UUID
  public let kind: ItemShareKind
  public let path: String?
  public let recipientName: String?
  public let label: String?
  public let expiration: String?
  let wireShareID: Data
  let exactIdentity: AccountShareInventoryIdentity?
  let verifiedPermissions: ItemSharePermissions

  /// Whether this row has enough exact server identity for a fresh read-only lookup.
  public var canOpenDetails: Bool { exactIdentity != nil }

  var customMirror: Mirror { Mirror(self, children: [:]) }
}

struct AccountShareInventoryIdentity: Equatable, Sendable, CustomReflectable {
  let accountID: Data
  let server: Data
  let shareID: Data
  let resourceID: Data
  let kind: ItemShareKind
  let recipientID: Data?
  let ordinaryRecipient: Bool
  let isFolder: Bool?

  var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Sanitized, freshly revalidated details for one exact outgoing share.
public struct AccountShareInventoryDetails: Sendable {
  public let row: AccountShareInventoryRow
  public let permissions: ItemSharePermissions
  let grantIdentity: AccountShareInventoryIdentity?

  /// Only a reviewed, exact outgoing user or group grant can be revoked.
  public var canRevoke: Bool {
    guard let grantIdentity else { return false }
    guard grantIdentity.kind == .user || grantIdentity.kind == .group,
      grantIdentity.ordinaryRecipient, grantIdentity.recipientID != nil,
      grantIdentity.isFolder != nil,
      let shareID = String(data: grantIdentity.shareID, encoding: .utf8),
      (try? InternalSharePolicy.encodedID(shareID)) != nil
    else { return false }
    return true
  }

  /// Public links need a freshly located ordinary resource before the scoped
  /// PublicLinksClient can perform its exact direct-link preflight.
  public var canRevokePublicLink: Bool {
    guard row.kind == .publicLink, let identity = grantIdentity, identity.kind == .publicLink,
      publicLinkLocatePattern != nil,
      let shareID = String(data: identity.shareID, encoding: .utf8),
      (try? PublicLinkPolicy.encodedID(shareID)) != nil
    else { return false }
    return true
  }

  /// Whether this exact reviewed row has the minimum metadata for a fresh, exact-ID locate.
  public var canLocatePublicLinkResource: Bool { publicLinkLocatePattern != nil }

  /// Only an ordinary user or group share with exact resource and file-type
  /// metadata can be located from the account-wide inventory.
  public var canLocateOrdinaryShareResource: Bool { ordinaryShareLocatePattern != nil }

  var ordinaryShareLocatePattern: String? {
    guard let identity = grantIdentity,
      identity.kind == .user || identity.kind == .group,
      identity.ordinaryRecipient, identity.recipientID != nil, identity.isFolder != nil,
      let resourceID = String(data: identity.resourceID, encoding: .utf8),
      !resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return Self.safeLocatePattern(row.path)
  }

  var publicLinkLocatePattern: String? {
    guard let identity = grantIdentity,
      identity.kind == .publicLink, identity.isFolder != nil,
      let resourceID = String(data: identity.resourceID, encoding: .utf8),
      !resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      case .recognizedBits(let permissions) = self.permissions,
      (identity.isFolder == true ? [1, 4, 5, 15] : [1, 3]).contains(permissions)
    else { return nil }
    return Self.safeLocatePattern(row.path)
  }

  private static func safeLocatePattern(_ path: String?) -> String? {
    guard let path, path.utf8.count <= 4_096, !path.contains("://"), !path.contains("\\"),
      !path.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || $0.value == 0xFFFE || $0.value == 0xFFFF
      })
    else { return nil }
    let name = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let name, !name.isEmpty, name != ".", name != ".." else { return nil }
    return name
  }

  var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The outgoing shares and links returned by the server for the selected account.
public struct AccountShareInventory: Sendable {
  public let accountID: String
  public let server: URL
  public let rows: [AccountShareInventoryRow]
}

public enum ItemSharingError: Error, Equatable, Sendable, LocalizedError {
  case unsupported
  case ocs(Int)
  case inventoryRowUnavailable

  public var errorDescription: String? {
    switch self {
    case .unsupported: "This server does not advertise sharing support."
    case .ocs(let status): CloudError.http(status).localizedDescription
    case .inventoryRowUnavailable: "This share is no longer available in the current account."
    }
  }
}
