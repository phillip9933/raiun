import Foundation

public struct GuestRole: Equatable, Sendable {
  public let id: String
  public let name: String
  public var key: Data { Data(id.utf8) }
}

/// Sender-side metadata only. No invitation URL, token or recipient session is retained.
public struct GuestPermission: Equatable, Sendable {
  public let id: String
  public let email: String
  public let roles: [String]
  public let expirationDateTime: String?
  public var key: Data { Data(id.utf8) }
}

/// A fresh inspection, not an effective-permissions grant or an atomic snapshot.
public struct GuestPermissionsListing: Sendable {
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let item: CloudItem
  public let guests: [GuestPermission]
  public let roles: [GuestRole]
}
