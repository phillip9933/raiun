import Foundation

public struct SpaceMember: Sendable {
  public enum Kind: Equatable, Sendable { case user, group }
  public let id: String
  public let identityID: String
  public let name: String
  public let kind: Kind
  public let roles: [String]
  public var key: Data { Data(id.utf8) }
}

public struct SpaceMemberRole: Sendable {
  public let id: String
  public let name: String
  public var key: Data { Data(id.utf8) }
}

/// Read-only metadata, not effective access, mutation authority or an atomic snapshot.
public struct SpaceMembersListing: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let members: [SpaceMember]
  /// nil means the annotation was not supplied; an empty array was explicitly supplied.
  public let allowedRoles: [SpaceMemberRole]?
  public let allowedActions: [String]?
}

/// Project Spaces only. No member invitation, role update or removal API exists here.
public struct SpaceMembersClient: Sendable {
  private let account: CloudAccount
  private let metadataTransport: any HTTPTransport
  private let permissionsTransport: any HTTPTransport

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    permissionsTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    self.metadataTransport = metadataTransport
    self.permissionsTransport =
      permissionsTransport ?? SpaceMembersTransport(server: account.server)
  }

  public func list(in space: CloudSpace, credential: AccessCredential) async throws
    -> SpaceMembersListing
  {
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(space.davRoot)
    guard SpaceMembersParser.validText(account.id, maximum: 4_096),
      SpaceMembersParser.validText(space.rootItemID, maximum: 4_096)
    else { throw CloudError.invalidEndpoint }
    let endpoint = try SpaceMembersEndpoint(server: account.server, driveID: space.id)
    let discovery = try await send(
      request(policy.graphEndpoint(), credential: credential), using: metadataTransport)
    let fresh = try SpaceMembersParser.project(discovery, captured: space, policy: policy)
    try Task.checkCancellation()
    let request = try request(endpoint.url, credential: credential)
    try SpaceMembersEndpoint.admit(request, server: account.server)
    let response = try await send(request, using: permissionsTransport)
    let parsed = try SpaceMembersParser.permissions(response)
    try Task.checkCancellation()
    return SpaceMembersListing(
      accountID: account.id, space: fresh, members: parsed.members,
      allowedRoles: parsed.roles, allowedActions: parsed.actions)
  }

  private func request(_ url: URL, credential: AccessCredential) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    return request
  }

  private func send(_ request: URLRequest, using transport: any HTTPTransport) async throws
    -> HTTPResponse
  {
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(
        request, maximumResponseBytes: SpaceMembersParser.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= SpaceMembersParser.maximumBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    return response
  }
}
