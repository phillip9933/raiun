import Foundation

/// The v1 companion uses origin-root routes, independently of its web app entrypoint.
public struct WorkflowProcessingClient: Sendable {
  let origin: String
  let endpoint: EndpointPolicy
  let transport: any HTTPTransport
  let inboxPath: WorkflowProcessingPath
  let documentsPath: WorkflowProcessingPath?
  let spaceID: String
  let sameSpace: Bool
  let sessionID: UUID
  let disallowsCellular: Bool
  let requireCurrent: @Sendable () async throws -> Void

  public init(
    inbox: WorkflowFolderBinding, documents: WorkflowFolderBinding?, account: CloudAccount,
    sessionID: UUID, disallowsCellular: Bool,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws {
    try self.init(
      inbox: inbox, documents: documents, account: account, sessionID: sessionID,
      disallowsCellular: disallowsCellular, transport: URLSessionTransport(),
      requireCurrent: requireCurrent)
  }

  init(
    inbox: WorkflowFolderBinding, documents: WorkflowFolderBinding?, account: CloudAccount,
    sessionID: UUID, disallowsCellular: Bool, transport: any HTTPTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws {
    try inbox.validate(for: account, role: .inbox)
    try documents?.validate(for: account, role: .documents)
    _ = try EndpointPolicy(server: account.server)
    guard account.server.path == "" || account.server.path == "/",
      var parts = URLComponents(url: account.server, resolvingAgainstBaseURL: false),
      let host = parts.host?.lowercased()
    else { throw WorkflowProcessingError.unavailable }
    parts.scheme = "https"
    parts.host = host
    parts.path = ""
    if parts.port == 443 { parts.port = nil }
    guard let normalized = parts.string, normalized.utf8.allSatisfy({ 33...126 ~= $0 }),
      let canonicalServer = parts.url, Self.validSpace(inbox.space.id)
    else { throw WorkflowProcessingError.unavailable }
    endpoint = try EndpointPolicy(server: canonicalServer)
    origin = normalized
    inboxPath = try WorkflowProcessingPath(binding: inbox)
    documentsPath = try documents.map(WorkflowProcessingPath.init(binding:))
    spaceID = inbox.space.id
    sameSpace =
      documents.map {
        workflowExact($0.space.id, inbox.space.id)
          && workflowExact($0.space.rootItemID, inbox.space.rootItemID)
          && workflowExact($0.space.davRoot.absoluteString, inbox.space.davRoot.absoluteString)
      } ?? false
    self.sessionID = sessionID
    self.disallowsCellular = disallowsCellular
    self.transport = transport
    self.requireCurrent = requireCurrent
  }

  public struct Discovery: Sendable {
    public let instance: String
    fileprivate let sessionID: UUID
    fileprivate let origin: String
  }

  public func discovery() async throws -> Discovery {
    let discovery = try WebExtensionConfigurationClient(
      server: endpoint.server, transport: transport)
    let config = try await discovery.read(
      disallowsCellular: disallowsCellular, requireCurrent: requireCurrent)
    guard try OpenCloudWebApps(configuration: config).apps.contains(.workflow) else {
      throw WorkflowProcessingError.unavailable
    }
    let response = try await send(path: "_workflow/api/healthz", limit: 8 * 1_024)
    let health = try decode(Health.self, response)
    guard health.service == "document-workflow", health.apiVersion == 1, health.ready,
      workflowSafeText(health.instance, limit: 128)
    else { throw WorkflowProcessingError.unavailable }
    return Discovery(instance: health.instance, sessionID: sessionID, origin: origin)
  }

  public func authenticate(
    _ credential: AccessCredential, after discovery: Discovery
  ) async throws -> WorkflowProcessingConnection {
    guard discovery.sessionID == sessionID, workflowExact(discovery.origin, origin),
      case .bearer = credential
    else { throw WorkflowProcessingError.unavailable }
    let authorization = try credential.header()
    let response = try await send(
      path: "graph/v1.0/me", authorization: authorization, limit: 64 * 1_024)
    let user = try decode(User.self, response)
    guard workflowSafeText(user.id, limit: 150) else {
      throw WorkflowProcessingError.invalidResponse
    }
    return WorkflowProcessingConnection(
      client: self, accountID: user.id, authorization: authorization)
  }

  func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
    guard let decoded = try? JSONDecoder().decode(type, from: data) else {
      throw WorkflowProcessingError.invalidResponse
    }
    return decoded
  }

  private struct Health: Decodable {
    let service: String
    let apiVersion: Int
    let ready: Bool
    let instance: String
  }

  private struct User: Decodable { let id: String }

  enum Operation: String {
    case status, intake, job, approve, reject, apply, reconcile

    var changesState: Bool {
      switch self {
      case .approve, .reject, .apply, .reconcile: true
      case .status, .intake, .job: false
      }
    }
  }

  func post(
    _ operation: Operation, authorization: String, body: [String: Any], limit: Int
  ) async throws -> Data {
    try await send(
      path: "_workflow/api/\(operation.rawValue)", authorization: authorization,
      post: try JSONSerialization.data(withJSONObject: body), limit: limit,
      trackOutcome: operation.changesState)
  }

  private func send(
    path: String, authorization: String? = nil, post: Data? = nil, limit: Int,
    trackOutcome: Bool = false
  ) async throws -> Data {
    let target = endpoint.server.appendingPathComponent(path, isDirectory: false)
    try endpoint.sameOrigin(target)
    var request = URLRequest(
      url: target, cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: trackOutcome ? 30 : 20)
    request.httpMethod = post == nil ? "GET" : "POST"
    request.allowsCellularAccess = !disallowsCellular
    request.httpShouldHandleCookies = false
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    if let post {
      request.httpBody = post
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue(origin, forHTTPHeaderField: "Origin")
      request.setValue(spaceID, forHTTPHeaderField: "X-Workflow-Space")
    }
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await transport.send(request, maximumResponseBytes: limit)
      try await requireCurrent()
      try Task.checkCancellation()
      guard let url = response.url, workflowExact(url.absoluteString, target.absoluteString),
        response.contentRange == nil, !(300..<400).contains(response.status)
      else { throw WorkflowProcessingError.invalidResponse }
      guard response.status == 200 else { throw CloudError.http(response.status) }
      guard !response.body.isEmpty, response.body.count <= limit else {
        throw WorkflowProcessingError.invalidResponse
      }
      return response.body
    } catch {
      if trackOutcome { throw WorkflowProcessingError.outcomeUncertain }
      throw error
    }
  }

  private static func validSpace(_ value: String) -> Bool {
    (1...400).contains(value.utf16.count) && value != "." && value != ".."
      && value.unicodeScalars.allSatisfy {
        $0.value > 32 && $0.value < 127 && !"/\\?#%".unicodeScalars.contains($0)
      }
  }
}
