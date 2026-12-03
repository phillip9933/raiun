import Foundation

/// Memory-only input. Callers must discard the password when the form closes.
public struct PublicLinkDraft: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  public let label: String
  public let password: String
  /// A Gregorian calendar date in UTC, in YYYY-MM-DD form; nil means no expiry.
  public let expiryString: String?

  public init(label: String = "", password: String, expiryString: String? = nil) {
    self.label = label
    self.password = password
    self.expiryString = expiryString
  }

  public var description: String { "PublicLinkDraft(<redacted>)" }
  public var debugDescription: String { description }
}

/// Acknowledges the response, without retaining or exposing a public URL.
public struct PublicLinkAcknowledgement: Sendable {
  public let shareID: String
}

/// A freshly retrieved URL for an explicit user action. Never persist this value.
public struct TransientPublicLink: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  private let value: URL

  init(_ value: URL) { self.value = value }

  public func urlForUserAction() -> URL { value }
  public var description: String { "TransientPublicLink(<redacted>)" }
  public var debugDescription: String { description }
}

public enum PublicLinkError: Error, Equatable, Sendable, LocalizedError {
  case passwordRequired
  case invalidDraft
  case unsupported
  case unverifiedShare
  case serverRejected(Int)
  /// A request may have reached the server. Refresh before taking another action.
  case outcomeUncertain

  public var errorDescription: String? {
    switch self {
    case .passwordRequired: "Choose a password for the new public link."
    case .invalidDraft: "Check the link name, password and UTC expiration date."
    case .unsupported: "This server does not advertise support for this public link action."
    case .unverifiedShare: "This link cannot be safely managed. Refresh its sharing details."
    case .serverRejected(let status): "The server refused the public link action (\(status))."
    case .outcomeUncertain:
      "The public link action could not be confirmed. Refresh sharing details before trying again."
    }
  }
}
