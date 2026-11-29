import Foundation

/// A verified action response, not proof of a refreshed sharing list or access.
public struct InternalShareAcknowledgement: Sendable {
  public let shareID: String
}

public enum InternalShareError: Error, Equatable, Sendable, LocalizedError {
  case invalidRecipient, invalidPermissions, unverifiedShare
  case serverRejected(Int)
  /// A request may have reached the server. Refresh before another action.
  case outcomeUncertain

  public var errorDescription: String? {
    switch self {
    case .invalidRecipient: "Choose a recipient from the current search results."
    case .invalidPermissions: "Choose supported permissions for this item."
    case .unverifiedShare: "Sharing details changed. Refresh before changing access."
    case .serverRejected(let status): "The server refused the sharing action (\(status))."
    case .outcomeUncertain:
      "The sharing action could not be confirmed. Refresh sharing before trying again."
    }
  }
}
