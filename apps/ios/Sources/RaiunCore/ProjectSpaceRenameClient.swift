import Foundation

public enum ProjectSpaceRenameError: Error, Equatable, Sendable {
  case invalidName
  case invalidDescription
  case invalidQuota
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
    try ProjectSpaceEditEndpoint.admit(
      mutation, server: account.server, driveID: captured.id, field: .name, value: name)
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

  public static func normalizedDescription(_ proposed: String) throws -> String {
    let value = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard SpaceMembersParser.validDescription(value) else {
      throw ProjectSpaceRenameError.invalidDescription
    }
    return value
  }

  /// Updates only an ordinary project Space description after a fresh server comparison.
  public func updateDescription(
    _ captured: CloudSpace, to proposedDescription: String, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudSpace {
    let description = try Self.normalizedDescription(proposedDescription)
    guard captured.isProject == true else { throw ProjectSpaceRenameError.changed }
    try await requireCurrent()
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(captured.davRoot)
    guard SpaceMembersParser.validText(captured.id, maximum: 4_096),
      captured.rootItemID.utf8.elementsEqual(captured.id.utf8),
      SpaceMembersParser.validDescription(captured.presentation?.description ?? "")
    else { throw ProjectSpaceRenameError.changed }

    let graph = OpenCloudClient(account: account, transport: transport)
    let preflight = try await graph.listSpacesWithRawProjectDescription(
      captured, credential: credential, requireCurrent: requireCurrent)
    let expected = captured.presentation?.description ?? ""
    let preflightMatches = preflight.spaces.filter { $0.id.utf8.elementsEqual(captured.id.utf8) }
    guard preflightMatches.count == 1, let current = preflightMatches.first,
      current.isProject == true,
      current.name.utf8.elementsEqual(captured.name.utf8),
      current.rootItemID.utf8.elementsEqual(captured.rootItemID.utf8),
      current.davRoot.absoluteString.utf8.elementsEqual(captured.davRoot.absoluteString.utf8),
      preflight.description.text.utf8.elementsEqual(expected.utf8)
    else { throw ProjectSpaceRenameError.changed }
    guard !description.utf8.elementsEqual(expected.utf8) else { return captured }

    let endpoint = try Self.driveEndpoint(server: account.server, driveID: captured.id)
    try policy.sameOrigin(endpoint)
    let body = try JSONEncoder().encode(ProjectSpaceDescriptionBody(description: description))
    let mutation = try request(endpoint, credential: credential, method: "PATCH", body: body)
    try ProjectSpaceEditEndpoint.admit(
      mutation, server: account.server, driveID: captured.id, field: .description,
      value: description)
    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await transport.send(mutation, maximumResponseBytes: Self.maximumBytes)
      try await requireCurrent()
      try validate(response, for: mutation, status: 200)
      let patchedDescription = try Self.parseDriveDescription(
        response.body, account: account, captured: captured)
      guard patchedDescription.utf8.elementsEqual(description.utf8) else {
        throw CloudError.invalidResponse
      }
      let refreshed = try await graph.listSpacesWithRawProjectDescription(
        captured, credential: credential, requireCurrent: requireCurrent)
      let verified = try Self.verifiedProject(
        refreshed.spaces, matching: captured, expectedName: captured.name)
      guard
        refreshed.description.text.utf8.elementsEqual(description.utf8),
        (verified.presentation?.description ?? "").utf8.elementsEqual(description.utf8)
      else { throw CloudError.invalidResponse }
      return verified
    } catch {
      // The server may have applied the PATCH even when its response or reread failed.
      throw ProjectSpaceRenameError.outcomeUncertain
    }
  }

  /// Changes only the quota of one ordinary project Space after a fresh Graph comparison.
  public func updateQuota(
    _ captured: CloudSpace, to proposedTotalBytes: Int64, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> CloudSpace {
    guard proposedTotalBytes > 0 else { throw ProjectSpaceRenameError.invalidQuota }
    guard captured.isProject == true else { throw ProjectSpaceRenameError.changed }
    try await requireCurrent()
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(captured.davRoot)
    guard SpaceMembersParser.validText(captured.id, maximum: 4_096),
      captured.rootItemID.utf8.elementsEqual(captured.id.utf8),
      let capturedTotal = captured.presentation?.totalBytes
    else { throw ProjectSpaceRenameError.changed }

    let graph = OpenCloudClient(account: account, transport: transport)
    let preflight = try await graph.listSpacesWithRawProjectQuota(
      captured, credential: credential, requireCurrent: requireCurrent)
    _ = try Self.verifiedProject(
      preflight.spaces, matching: captured, expectedName: captured.name)
    guard preflight.quota.total == capturedTotal else {
      throw ProjectSpaceRenameError.changed
    }
    guard proposedTotalBytes != capturedTotal else {
      return try Self.verifiedProject(
        preflight.spaces, matching: captured, expectedName: captured.name)
    }

    let endpoint = try Self.driveEndpoint(server: account.server, driveID: captured.id)
    try policy.sameOrigin(endpoint)
    let body = try JSONEncoder().encode(ProjectSpaceQuotaBody(total: proposedTotalBytes))
    let mutation = try request(endpoint, credential: credential, method: "PATCH", body: body)
    try ProjectSpaceEditEndpoint.admitQuota(
      mutation, server: account.server, driveID: captured.id, total: proposedTotalBytes)
    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await transport.send(mutation, maximumResponseBytes: Self.maximumBytes)
      try await requireCurrent()
      try validate(response, for: mutation, status: 200)
      let acknowledgedQuota = try Self.parseDriveQuota(
        response.body, account: account, captured: captured)
      guard acknowledgedQuota.total == proposedTotalBytes else {
        throw CloudError.invalidResponse
      }
      let refreshed = try await graph.listSpacesWithRawProjectQuota(
        captured, credential: credential, requireCurrent: requireCurrent)
      let verified = try Self.verifiedProject(
        refreshed.spaces, matching: captured, expectedName: captured.name)
      guard refreshed.quota.total == proposedTotalBytes,
        verified.presentation?.totalBytes == proposedTotalBytes,
        verified.presentation?.reportedUsedBytes != nil
      else { throw CloudError.invalidResponse }
      return verified
    } catch {
      // Once dispatched, a failed response or reread cannot prove whether the quota changed.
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
    try parseDriveObject(body, account: account, captured: captured).space
  }

  private static func parseDriveObject(
    _ body: Data, account: CloudAccount, captured: CloudSpace,
    vault: EncryptedSpaceMembership? = nil
  ) throws -> (space: CloudSpace, fields: [String: Any]) {
    guard let drive = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
      let id = drive["id"] as? String, id.utf8.elementsEqual(captured.id.utf8),
      drive["driveType"] as? String == "project",
      let name = drive["name"] as? String, SpaceMembersParser.validText(name, maximum: 4_096),
      let root = drive["root"] as? [String: Any], root["deleted"] == nil,
      let rootID = root["id"] as? String, rootID.utf8.elementsEqual(captured.rootItemID.utf8),
      let rawURL = root["webDavUrl"] as? String,
      rawURL.utf8.elementsEqual(captured.davRoot.absoluteString.utf8),
      let davRoot = URL(string: rawURL)
    else { throw CloudError.invalidResponse }
    if let vault {
      guard drive["@libre.graph.contentType"] as? String == "application/vnd.opencloud.vault",
        vault.accepts(id: id, root: rootID, name: name, url: davRoot)
      else { throw CloudError.invalidResponse }
    } else if drive["@libre.graph.contentType"] != nil {
      throw CloudError.invalidResponse
    }
    try EndpointPolicy(server: account.server).davRoot(davRoot)
    return (
      CloudSpace(id: id, name: name, davRoot: davRoot, rootItemID: rootID, isProject: true), drive
    )
  }

  private static func parseDriveDescription(
    _ body: Data, account: CloudAccount, captured: CloudSpace
  ) throws -> String {
    let parsed = try parseDriveObject(body, account: account, captured: captured)
    guard parsed.space.name.utf8.elementsEqual(captured.name.utf8),
      let description = parsed.fields["description"] as? String,
      SpaceMembersParser.validDescription(description)
    else { throw CloudError.invalidResponse }
    return description
  }

  private static func parseDriveQuota(
    _ body: Data, account: CloudAccount, captured: CloudSpace
  ) throws -> SpaceMembersParser.RawQuota {
    let parsed = try parseDriveObject(body, account: account, captured: captured)
    guard parsed.space.name.utf8.elementsEqual(captured.name.utf8) else {
      throw CloudError.invalidResponse
    }
    return try SpaceMembersParser.rawQuota(parsed.fields["quota"])
  }

  private static func verifiedProject(
    _ spaces: [CloudSpace], matching captured: CloudSpace, expectedName: String
  ) throws -> CloudSpace {
    let matches = spaces.filter { $0.id.utf8.elementsEqual(captured.id.utf8) }
    guard matches.count == 1, let current = matches.first,
      current.isProject == true, current.name.utf8.elementsEqual(expectedName.utf8),
      current.rootItemID.utf8.elementsEqual(captured.rootItemID.utf8),
      current.davRoot.absoluteString.utf8.elementsEqual(captured.davRoot.absoluteString.utf8)
    else { throw CloudError.invalidResponse }
    return current
  }

}

private struct ProjectSpaceRenameBody: Codable { let name: String }
private struct ProjectSpaceDescriptionBody: Codable { let description: String }
private struct ProjectSpaceQuotaBody: Encodable {
  private struct Quota: Encodable { let total: Int64 }
  private let quota: Quota
  init(total: Int64) { quota = Quota(total: total) }
}

private enum ProjectSpaceEditEndpoint {
  enum Field: Equatable { case name, description, quota }

  static func admit(
    _ request: URLRequest, server: URL, driveID: String, field: Field, value: String
  ) throws {
    guard field != .quota else { throw CloudError.invalidEndpoint }
    let payload = try validatedPayload(request, server: server, driveID: driveID, field: field)
    let key = field == .name ? "name" : "description"
    let normalized: String?
    switch field {
    case .name: normalized = try? ProjectSpaceCreationClient.normalizedName(value)
    case .description: normalized = try? ProjectSpaceRenameClient.normalizedDescription(value)
    case .quota: normalized = nil
    }
    guard Set(payload.keys) == [key], let supplied = payload[key] as? String,
      let normalized, normalized.utf8.elementsEqual(value.utf8),
      supplied.utf8.elementsEqual(value.utf8)
    else { throw CloudError.invalidEndpoint }
  }

  static func admitQuota(
    _ request: URLRequest, server: URL, driveID: String, total: Int64
  ) throws {
    guard total > 0 else { throw CloudError.invalidEndpoint }
    let payload = try validatedPayload(request, server: server, driveID: driveID, field: .quota)
    guard Set(payload.keys) == ["quota"],
      let quota = payload["quota"] as? [String: Any], Set(quota.keys) == ["total"],
      SpaceMembersParser.nonnegativeInteger(quota["total"]) == total
    else { throw CloudError.invalidEndpoint }
  }

  private static func validatedPayload(
    _ request: URLRequest, server: URL, driveID: String, field: Field
  ) throws -> [String: Any] {
    let policy = try EndpointPolicy(server: server)
    guard let url = request.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url)
    let maximumBodyBytes = field == .name ? 2_048 : 4_096
    guard request.httpMethod == "PATCH", request.httpBodyStream == nil,
      url.query == nil, url.fragment == nil,
      url.absoluteString.utf8.elementsEqual(
        try ProjectSpaceRenameClient.driveEndpoint(server: server, driveID: driveID)
          .absoluteString.utf8),
      request.value(forHTTPHeaderField: "Content-Type") == "application/json",
      let body = request.httpBody, body.count <= maximumBodyBytes,
      let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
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
    return payload
  }

  private static func validAuthorization(_ value: String) -> Bool {
    let fields = value.split(separator: " ", omittingEmptySubsequences: false)
    return (value.hasPrefix("Bearer ") || value.hasPrefix("Basic "))
      && fields.count == 2 && fields[1].isEmpty == false && value.utf8.count <= 65_536
      && value.utf8.allSatisfy({ $0 >= 32 && $0 < 127 })
  }
}

extension ProjectSpaceRenameClient {
  /// The Graph metadata is public to the server. Never include a password, key or a vault item name.
  public enum VaultField: Sendable {
    case name(String)
    case description(String)
    case quota(Int64)

    fileprivate func verify(_ row: [String: Any]) throws {
      switch self {
      case .name(let name):
        guard let current = row["name"] as? String, current.utf8.elementsEqual(name.utf8) else {
          throw ProjectSpaceRenameError.changed
        }
      case .description(let description):
        let value = row["description"] ?? ""
        guard let current = value as? String, SpaceMembersParser.validDescription(current),
          current.utf8.elementsEqual(description.utf8)
        else { throw ProjectSpaceRenameError.changed }
      case .quota(let total):
        guard try SpaceMembersParser.rawQuota(row["quota"]).total == total else {
          throw ProjectSpaceRenameError.changed
        }
      }
    }
  }

  public func editVault(
    _ vault: EncryptedSpaceMembership, field: VaultField, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    let space = vault.space
    guard vault.locator.isProject, space.id.utf8.elementsEqual(space.rootItemID.utf8),
      vault.locator.accountID.utf8.elementsEqual(account.id.utf8),
      vault.locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw ProjectSpaceRenameError.changed }
    let endpoint = try Self.driveEndpoint(server: account.server, driveID: space.id)
    let original: VaultField
    let expected: EncryptedSpaceMembership
    let mutation: URLRequest
    switch field {
    case .name(let name):
      original = .name(space.name)
      expected = vault.expectingName(name)
      mutation = try request(
        endpoint, credential: credential, method: "PATCH",
        body: JSONEncoder().encode(ProjectSpaceRenameBody(name: name)))
      try ProjectSpaceEditEndpoint.admit(
        mutation, server: account.server, driveID: space.id, field: .name, value: name)
    case .description(let description):
      original = .description(space.presentation?.description ?? "")
      expected = vault
      mutation = try request(
        endpoint, credential: credential, method: "PATCH",
        body: JSONEncoder().encode(ProjectSpaceDescriptionBody(description: description)))
      try ProjectSpaceEditEndpoint.admit(
        mutation, server: account.server, driveID: space.id, field: .description, value: description
      )
    case .quota(let total):
      guard let previous = space.presentation?.totalBytes else {
        throw ProjectSpaceRenameError.invalidQuota
      }
      original = .quota(previous)
      expected = vault
      mutation = try request(
        endpoint, credential: credential, method: "PATCH",
        body: JSONEncoder().encode(ProjectSpaceQuotaBody(total: total)))
      try ProjectSpaceEditEndpoint.admitQuota(
        mutation, server: account.server, driveID: space.id, total: total)
    }
    let graph = OpenCloudClient(account: account, transport: transport)
    try await graph.verifyEncryptedProject(
      vault, credential: credential, requireCurrent: requireCurrent, checkFields: original.verify)
    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await send(mutation, requireCurrent: requireCurrent)
      let updated = try Self.parseDriveObject(
        response.body, account: account, captured: space, vault: expected)
      try field.verify(updated.fields)
      try await graph.verifyEncryptedProject(
        expected, credential: credential, requireCurrent: requireCurrent, checkFields: field.verify)
    } catch {
      throw ProjectSpaceRenameError.outcomeUncertain
    }
  }
}
