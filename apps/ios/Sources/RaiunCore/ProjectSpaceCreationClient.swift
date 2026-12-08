import Foundation

public enum ProjectSpaceCreationError: Error, Equatable, Sendable {
  case invalidName
  case permissionDenied
  case admissionEndedBeforeDispatch
  case outcomeUncertain
}

/// A valid creation acknowledgement. Discovery can be retried without another create.
public struct ProjectSpaceCreationReceipt: Sendable {
  public let space: CloudSpace
  public let accountID: String
  public let server: URL
  public let graphUserID: String

  init(space: CloudSpace, account: CloudAccount, graphUserID: String) {
    self.space = space
    accountID = account.id
    server = account.server
    self.graphUserID = graphUserID
  }
}

public struct ProjectSpaceCreationClient: Sendable {
  private static let createPermission = "Drives.Create.all"
  private static let maximumBytes = 256 * 1_024
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public static func normalizedName(_ name: String) throws -> String {
    let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let forbidden = CharacterSet(charactersIn: "/\\.:?*\"<>|").union(.controlCharacters)
    guard (1...255).contains(normalized.utf8.count),
      !name.unicodeScalars.contains(where: { forbidden.contains($0) })
    else { throw ProjectSpaceCreationError.invalidName }
    return normalized
  }

  public func checkPermission(
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Bool {
    let userID = try await currentUserID(credential: credential, requireCurrent: requireCurrent)
    return try await hasCreatePermission(
      for: userID, credential: credential, requireCurrent: requireCurrent)
  }

  /// Uses a fresh effective permission and records the pending attempt before the request.
  /// The callbacks must persist the attempt and its exact acknowledgement before returning.
  public func create(
    name: String, credential: AccessCredential,
    beforeDispatch: @Sendable (String) async throws -> Void,
    recordAcknowledgement: @Sendable (ProjectSpaceCreationReceipt) async throws -> Void,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> ProjectSpaceCreationReceipt {
    let normalized = try Self.normalizedName(name)
    let userID = try await currentUserID(credential: credential, requireCurrent: requireCurrent)
    guard
      try await hasCreatePermission(
        for: userID, credential: credential, requireCurrent: requireCurrent)
    else { throw ProjectSpaceCreationError.permissionDenied }
    let request = try self.request(
      "graph/v1.0/drives", credential: credential,
      body: try JSONEncoder().encode(CreationBody(name: normalized)))
    try await requireCurrent()
    try Task.checkCancellation()
    try await beforeDispatch(userID)
    do {
      try await requireCurrent()
      try Task.checkCancellation()
    } catch {
      // The caller can clear only this staged attempt without inferring what a cancellation meant.
      throw ProjectSpaceCreationError.admissionEndedBeforeDispatch
    }

    do {
      // A transport, status or metadata failure here can follow successful remote creation.
      let response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
      try validateResponse(response, for: request, status: 201)
      let space = try parseReceipt(response.body, expectedName: normalized)
      let receipt = ProjectSpaceCreationReceipt(
        space: space, account: account, graphUserID: userID)
      try await recordAcknowledgement(receipt)
      return receipt
    } catch {
      throw ProjectSpaceCreationError.outcomeUncertain
    }
  }

  /// Checks the authenticated identity and re-reads the Space list. It never sends a create.
  public func verify(
    _ receipt: ProjectSpaceCreationReceipt, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> CloudSpace? {
    guard receipt.accountID.utf8.elementsEqual(account.id.utf8),
      receipt.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw CloudError.invalidEndpoint }
    let candidate = receipt.space
    guard candidate.isProject == true,
      SpaceMembersParser.validText(candidate.id, maximum: 4_096),
      candidate.rootItemID.utf8.elementsEqual(candidate.id.utf8),
      candidate.davRoot.cloudPathSegments.last?.utf8.elementsEqual(candidate.id.utf8) == true,
      try Self.normalizedName(candidate.name).utf8.elementsEqual(candidate.name.utf8)
    else { throw CloudError.invalidResponse }
    try EndpointPolicy(server: account.server).davRoot(candidate.davRoot)
    let userID = try await currentUserID(credential: credential, requireCurrent: requireCurrent)
    guard userID.utf8.elementsEqual(receipt.graphUserID.utf8) else {
      throw CloudError.invalidResponse
    }
    return try await verifySpace(
      receipt.space, credential: credential, requireCurrent: requireCurrent)
  }

  private func verifySpace(
    _ space: CloudSpace, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> CloudSpace? {
    try await OpenCloudClient(account: account, transport: transport).verifiedCreatedProjectSpace(
      space, credential: credential, requireCurrent: requireCurrent)
  }

  /// Returns the current Graph subject without requiring permission to create a Space.
  private func currentUserID(
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> String {
    guard SpaceMembersParser.validText(account.id, maximum: 4_096) else {
      throw CloudError.invalidEndpoint
    }
    let request = try self.request("graph/v1.0/me", credential: credential)
    let response = try await read(request, requireCurrent: requireCurrent)
    let user = try Self.decode(GraphUser.self, response.body)
    guard SpaceMembersParser.validText(user.id, maximum: 4_096) else {
      throw CloudError.invalidResponse
    }
    return user.id
  }

  private func hasCreatePermission(
    for userID: String, credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Bool {
    let request = try self.request(
      "api/v0/settings/permissions-list", credential: credential,
      body: try JSONEncoder().encode(PermissionQuery(accountUUID: userID)))
    let response = try await read(request, requireCurrent: requireCurrent)
    let grants = try Self.decode(PermissionList.self, response.body).permissions
    guard grants.count <= 1_024,
      grants.allSatisfy({ SpaceMembersParser.validText($0, maximum: 256) })
    else { throw CloudError.invalidResponse }
    return grants.contains(where: { $0.utf8.elementsEqual(Self.createPermission.utf8) })
  }

  private func parseReceipt(_ body: Data, expectedName: String) throws -> CloudSpace {
    guard let drive = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
      let id = drive["id"] as? String, SpaceMembersParser.validText(id, maximum: 4_096),
      let name = drive["name"] as? String, name.utf8.elementsEqual(expectedName.utf8),
      let type = drive["driveType"] as? String, type.utf8.elementsEqual("project".utf8),
      drive["@libre.graph.contentType"] == nil,
      let root = drive["root"] as? [String: Any], root["deleted"] == nil,
      let rootID = root["id"] as? String, rootID.utf8.elementsEqual(id.utf8),
      let rawURL = root["webDavUrl"] as? String,
      SpaceMembersParser.validText(rawURL, maximum: 16_384),
      let url = URL(string: rawURL), url.absoluteString.utf8.elementsEqual(rawURL.utf8),
      url.cloudPathSegments.last?.utf8.elementsEqual(id.utf8) == true
    else { throw CloudError.invalidResponse }
    try EndpointPolicy(server: account.server).davRoot(url)
    return CloudSpace(id: id, name: name, davRoot: url, rootItemID: rootID, isProject: true)
  }

  private func request(_ path: String, credential: AccessCredential, body: Data? = nil) throws
    -> URLRequest
  {
    let policy = try EndpointPolicy(server: account.server)
    let url = account.server.appendingPathComponent(path)
    try policy.sameOrigin(url)
    var request = URLRequest(url: url)
    request.httpMethod = body == nil ? "GET" : "POST"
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

  private func read(
    _ request: URLRequest, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    try await requireCurrent()
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch {
      throw CloudError.network
    }
    try await requireCurrent()
    try Task.checkCancellation()
    try validateResponse(response, for: request, status: 200)
    return response
  }

  private func validateResponse(_ response: HTTPResponse, for request: URLRequest, status: Int)
    throws
  {
    guard response.body.count <= Self.maximumBytes else { throw CloudError.responseTooLarge }
    guard response.contentRange == nil, let url = request.url,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    guard response.status == status else { throw CloudError.http(response.status) }
  }

  private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
    do { return try JSONDecoder().decode(type, from: data) } catch {
      throw CloudError.invalidResponse
    }
  }

  private struct GraphUser: Decodable { let id: String }
  private struct CreationBody: Encodable { let name: String }
  private struct PermissionList: Decodable { let permissions: [String] }

  private struct PermissionQuery: Encodable {
    let accountUUID: String
    enum CodingKeys: String, CodingKey { case accountUUID = "account_uuid" }
  }
}
