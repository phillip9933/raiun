import Foundation

/// Explicit sender input. This candidate accepts optional whole-second UTC expiry only.
public struct GuestInvitationCreateDraft: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let email: String
  public let roleID: String
  public let expirationDateTime: String?

  public init(email: String, roleID: String, expirationDateTime: String? = nil) {
    self.email = email
    self.roleID = roleID
    self.expirationDateTime = expirationDateTime
  }
  public var description: String { "GuestInvitationCreateDraft(<redacted>)" }
  public var debugDescription: String { description }
  public func validate(now: Date = Date()) throws {
    try GuestInvitationCreatePolicy.validate(self, now: now)
  }
}

/// A request-bound acknowledgement, not proof of mail delivery or a refreshed inventory.
public struct GuestInvitationCreateReceipt: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let item: CloudItem
  public let permission: GuestPermission
  public var description: String { "GuestInvitationCreateReceipt(<redacted>)" }
  public var debugDescription: String { description }
}

public enum GuestInvitationCreateError: Error, Equatable, Sendable, LocalizedError {
  case invalidDraft, notAllowed, alreadyInvited
  /// POST may have changed the server, even when its response is an HTTP error.
  case outcomeUncertain

  public var requiresRefresh: Bool {
    self == .outcomeUncertain || self == .alreadyInvited
  }
  public var errorDescription: String? {
    switch self {
    case .invalidDraft: "Check the email address, role and future UTC expiration time."
    case .notAllowed: "The server did not advertise permission to create this guest invitation."
    case .alreadyInvited: "This guest already has an invitation. Refresh the guest inventory."
    case .outcomeUncertain:
      "The invitation could not be confirmed. It may have been sent. Refresh the guest inventory before another attempt."
    }
  }
}
