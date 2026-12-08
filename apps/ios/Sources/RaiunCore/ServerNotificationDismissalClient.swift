import Foundation

/// Explicit chosen IDs bound to the account which displayed them. This is not account authorization.
public struct ServerNotificationDismissalSelection: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let accountID: String
  public let server: URL
  public let ids: [String]

  public init(account: CloudAccount, ids: [String]) {
    accountID = account.id
    server = account.server
    self.ids = ids
  }
  public static func validateIDs(_ ids: [String]) throws {
    _ = try ServerNotificationDismissalPolicy.payload(ids)
  }

  public var description: String { "ServerNotificationDismissalSelection(<redacted>)" }
  public var debugDescription: String { description }
}

/// A DELETE acknowledgement, not a refreshed inbox or a change to the underlying share/resource.
public struct ServerNotificationDismissalReceipt: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let accountID: String
  public let server: URL
  public let ids: [String]
  public var description: String { "ServerNotificationDismissalReceipt(<redacted>)" }
  public var debugDescription: String { description }
}

public enum ServerNotificationDismissalError: Error, Equatable, Sendable, LocalizedError {
  case invalidSelection, staleSelection, outcomeUncertain
  public var requiresRefresh: Bool { self == .staleSelection || self == .outcomeUncertain }
  public var errorDescription: String? {
    switch self {
    case .invalidSelection:
      "Select known inbox notifications for this account. Global notices cannot be dismissed here."
    case .staleSelection:
      "The notification selection changed. Refresh the inbox before dismissing it."
    case .outcomeUncertain:
      "Dismissal could not be confirmed. Refresh and reconcile the inbox before another attempt."
    }
  }
}

/// One selected dismissal after a fresh inbox read. The caller retains account and task admission.
public struct ServerNotificationDismissalClient: Sendable {
  private let account: CloudAccount
  private let inbox: ServerNotificationsClient
  private let dismissalTransport: any HTTPTransport

  public init(
    account: CloudAccount, inboxTransport: any HTTPTransport = URLSessionTransport(),
    dismissalTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    inbox = ServerNotificationsClient(account: account, transport: inboxTransport)
    self.dismissalTransport =
      dismissalTransport ?? ServerNotificationDismissalTransport(server: account.server)
  }

  public func dismiss(
    _ selection: ServerNotificationDismissalSelection, credential: AccessCredential
  ) async throws -> ServerNotificationDismissalReceipt {
    try Task.checkCancellation()
    guard selection.accountID.utf8.elementsEqual(account.id.utf8),
      selection.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw ServerNotificationDismissalError.invalidSelection }
    // Validate the complete selection and request before even acquiring inbox metadata.
    let request = try ServerNotificationDismissalPolicy.request(
      server: account.server, ids: selection.ids, credential: credential)
    let current = try await inbox.list(credential: credential)
    try Task.checkCancellation()
    let keys = Set(current.map(\.key))
    guard selection.ids.allSatisfy({ keys.contains(Data($0.utf8)) }) else {
      throw ServerNotificationDismissalError.staleSelection
    }
    try Task.checkCancellation()
    do {
      let response = try await dismissalTransport.send(
        request, maximumResponseBytes: ServerNotificationDismissalPolicy.maximumResponseBytes)
      try Task.checkCancellation()
      // The tagged v9 handler returns an empty HTTP 200, not an OCS collection or 204.
      guard response.status == 200, response.body.isEmpty, response.contentRange == nil else {
        throw CloudError.invalidResponse
      }
      return ServerNotificationDismissalReceipt(
        accountID: account.id, server: account.server, ids: selection.ids)
    } catch {
      // Removing IDs may commit before its response is lost. Never replay here.
      throw ServerNotificationDismissalError.outcomeUncertain
    }
  }
}
