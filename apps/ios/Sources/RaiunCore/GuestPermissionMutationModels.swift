import Foundation

/// Both fields are explicit: nil expiry requests removal, not retention.
public struct GuestPermissionUpdateDraft: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let roleID: String
  public let expirationDateTime: String?

  public init(roleID: String, expirationDateTime: String?) {
    self.roleID = roleID
    self.expirationDateTime = expirationDateTime
  }

  public func validate(now: Date = Date()) throws {
    try GuestPermissionMutationPolicy.validate(self, now: now)
  }
  public var description: String { "GuestPermissionUpdateDraft(<redacted>)" }
  public var debugDescription: String { description }
}

/// A request acknowledgement. Revocation still needs a fresh inventory to confirm absence.
public struct GuestPermissionMutationReceipt: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public enum Action: Sendable { case update, revoke }
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let item: CloudItem
  public let action: Action
  public let previous: GuestPermission
  public let updated: GuestPermission?
  public var description: String { "GuestPermissionMutationReceipt(<redacted>)" }
  public var debugDescription: String { description }
}

public enum GuestPermissionMutationError: Error, Equatable, Sendable, LocalizedError {
  case invalidDraft, notAllowed, stalePermission, outcomeUncertain

  public var requiresRefresh: Bool {
    self == .stalePermission || self == .outcomeUncertain
  }
  public var errorDescription: String? {
    switch self {
    case .invalidDraft: "Check the role and future UTC expiration time."
    case .notAllowed: "The server did not advertise permission for this guest change."
    case .stalePermission: "The guest record changed. Refresh before making another change."
    case .outcomeUncertain:
      "The guest change could not be confirmed. It may have completed. Refresh and reconcile before another change."
    }
  }
}
