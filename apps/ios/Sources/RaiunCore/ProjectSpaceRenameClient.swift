import Foundation

public enum ProjectSpaceRenameError: Error, Equatable, Sendable {
  case invalidName
  case changed
  case outcomeUncertain
}

/// Renames one ordinary project Space after rechecking its current Graph identity.
public struct ProjectSpaceRenameClient: Sendable {
  private static let maximumBytes = 256 * 1_024
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func rename(
    _ captured: CloudSpace, to proposedName: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudSpace {
    let name: String
    do { name = try ProjectSpaceCreationClient.normalizedName(proposedName) } catch {
      throw ProjectSpaceRenameError.invalidName
    }
    guard captured.isProject == true else { throw ProjectSpaceRenameError.changed }
    try await requireCurrent()
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(captured.davRoot)
    guard SpaceMembersParser.validText(captured.id, maximum: 4_096),
      captured.rootItemID.utf8.elementsEqual(captured.id.utf8)
    else { throw ProjectSpaceRenameError.changed }

    let freshRequest = try request(policy.graphEndpoint(), credential: credential)
    let freshResponse = try await send(freshRequest, requireCurrent: requireCurrent)
    let fresh = try SpaceMembersParser.project(freshResponse, captured: captured, policy: policy)
    guard fresh.name.utf8.elementsEqual(captured.name.utf8) else {
      throw ProjectSpaceRenameError.changed
    }
    guard !name.utf8.elementsEqual(fresh.name.utf8) else { return captured }

    // The PATCH API exposes no conditional version token. This detects earlier changes, but
    // another administrator can still rename the Space between this read and our PATCH.
    let endpoint = try Self.driveEndpoint(server: account.server, driveID: captured.id)
    try policy.sameOrigin(endpoint)
    let body = try JSONEncoder().encode(ProjectSpaceRenameBody(name: name))
    let mutation = try request(endpoint, credential: credential, method: "PATCH", body: body)
    try SpaceRenameEndpoint.admit(mutation, server: account.server, driveID: captured.id)
    try await requireCurrent()
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(mutation, maximumResponseBytes: Self.maximumBytes)
      try await requireCurrent()
      try validate(response, for: mutation, status: 200)
      let updated = try Self.parseDrive(response.body, account: account, captured: captured)
      guard updated.name.utf8.elementsEqual(name.utf8) else {
        throw CloudError.invalidResponse
      }
      let refreshed = try await OpenCloudClient(account: account, transport: transport)
        .listSpaces(credential: credential, requireCurrent: requireCurrent)
      let matches = refreshed.filter { candidate in
        candidate.id.utf8.elementsEqual(captured.id.utf8)
      }
      guard matches.count == 1, let current = matches.first,
        current.isProject == true, current.name.utf8.elementsEqual(name.utf8),
        current.rootItemID.utf8.elementsEqual(captured.rootItemID.utf8),
        current.davRoot.absoluteString.utf8.elementsEqual(captured.davRoot.absoluteString.utf8)
      else { throw CloudError.invalidResponse }
      return current
    } catch {
      // A failed PATCH response cannot prove whether the server applied the rename.
      throw ProjectSpaceRenameError.outcomeUncertain
    }
  }

  private func request(
    _ url: URL, credential: AccessCredential, method: String = "GET", body: Data? = nil
  ) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = body
    }
    return request
  }

  private func send(
    _ request: URLRequest, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    try await requireCurrent()
    try Task.checkCancellation()
    let response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
    try await requireCurrent()
    try Task.checkCancellation()
    try validate(response, for: request, status: 200)
    return response
  }

  private func validate(_ response: HTTPResponse, for request: URLRequest, status: Int) throws {
    guard let responseURL = response.url?.absoluteString,
      let requestURL = request.url?.absoluteString,
      response.body.count <= Self.maximumBytes,
      response.contentRange == nil,
      responseURL.utf8.elementsEqual(requestURL.utf8),
      response.status == status
    else { throw CloudError.invalidResponse }
  }

  fileprivate static func driveEndpoint(server: URL, driveID: String) throws -> URL {
    guard
      var parts = URLComponents(
        url: server.appendingPathComponent("graph/v1.0/drives"), resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    parts.percentEncodedPath += "/" + (try SpaceMembersEndpoint.segment(driveID))
    guard let endpoint = parts.url else { throw CloudError.invalidEndpoint }
    return endpoint
  }

  private static func parseDrive(
    _ body: Data, account: CloudAccount, captured: CloudSpace
  ) throws -> CloudSpace {
    guard let drive = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
      let id = drive["id"] as? String, id.utf8.elementsEqual(captured.id.utf8),
      drive["driveType"] as? String == "project", drive["@libre.graph.contentType"] == nil,
      let name = drive["name"] as? String, SpaceMembersParser.validText(name, maximum: 4_096),
      let root = drive["root"] as? [String: Any], root["deleted"] == nil,
      let rootID = root["id"] as? String, rootID.utf8.elementsEqual(captured.rootItemID.utf8),
      let rawURL = root["webDavUrl"] as? String,
      rawURL.utf8.elementsEqual(captured.davRoot.absoluteString.utf8),
      let davRoot = URL(string: rawURL)
    else { throw CloudError.invalidResponse }
    try EndpointPolicy(server: account.server).davRoot(davRoot)
    return CloudSpace(id: id, name: name, davRoot: davRoot, rootItemID: rootID, isProject: true)
  }

}

private struct ProjectSpaceRenameBody: Codable { let name: String }

private enum SpaceRenameEndpoint {
  static func admit(_ request: URLRequest, server: URL, driveID: String) throws {
    let policy = try EndpointPolicy(server: server)
    guard let url = request.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url)
    guard request.httpMethod == "PATCH", request.httpBodyStream == nil,
      url.query == nil, url.fragment == nil,
      url.absoluteString.utf8.elementsEqual(
        try ProjectSpaceRenameClient.driveEndpoint(server: server, driveID: driveID)
          .absoluteString.utf8),
      request.value(forHTTPHeaderField: "Content-Type") == "application/json",
      let body = request.httpBody, body.count <= 2_048,
      let payload = try? JSONDecoder().decode(ProjectSpaceRenameBody.self, from: body),
      try ProjectSpaceCreationClient.normalizedName(payload.name).utf8.elementsEqual(
        payload.name.utf8),
      !request.httpShouldHandleCookies,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil,
      Self.validAuthorization(request.value(forHTTPHeaderField: "Authorization") ?? ""),
      request.allHTTPHeaderFields?.keys.allSatisfy({
        [
          "authorization", "accept", "cache-control", "content-type", "x-requested-with",
          "x-request-id",
        ]
        .contains($0.lowercased())
      }) == true
    else { throw CloudError.invalidEndpoint }
  }

  private static func validAuthorization(_ value: String) -> Bool {
    let fields = value.split(separator: " ", omittingEmptySubsequences: false)
    return (value.hasPrefix("Bearer ") || value.hasPrefix("Basic "))
      && fields.count == 2 && fields[1].isEmpty == false && value.utf8.count <= 65_536
      && value.utf8.allSatisfy({ $0 >= 32 && $0 < 127 })
  }
}
