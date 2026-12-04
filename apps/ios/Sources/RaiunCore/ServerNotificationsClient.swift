import Foundation

/// Untrusted display metadata, with no navigation, resource or dismissal authority.
public struct ServerNotification: Sendable, Equatable {
  public let id: String
  public let subject: String
  public let message: String
  public let recordedAt: Date
  public let isShare: Bool
  public var key: Data { Data(id.utf8) }
}

public enum ServerNotificationsError: LocalizedError, Equatable, Sendable {
  case ocs(Int)

  public var errorDescription: String? { "The server refused the notifications request." }
}

/// Reads one account's OCS inbox. The caller supplies and owns current account authorization.
/// The default transport refuses redirects, cookies, credential storage and disk caching.
public struct ServerNotificationsClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func list(credential: AccessCredential) async throws -> [ServerNotification] {
    try Task.checkCancellation()
    guard !account.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      account.id.utf8.count <= 1_024,
      !account.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: account.server)
    let endpoint = account.server.appendingPathComponent(
      "ocs/v2.php/apps/notifications/api/v1/notifications")
    try policy.sameOrigin(endpoint)
    var request = URLRequest(url: endpoint)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    let response: HTTPResponse
    do {
      response = try await transport.send(
        request, maximumResponseBytes: ServerNotificationsParser.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    return try ServerNotificationsParser.parse(response)
  }
}
