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
