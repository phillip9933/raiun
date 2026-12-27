import Foundation

/// Reads the public OpenCloud Web configuration at the admitted installation path.
public struct WebExtensionConfigurationClient: Sendable {
  static let maximumResponseBytes = 256 * 1_024
  private let policy: EndpointPolicy
  private let transport: any HTTPTransport

  public init(server: URL) throws {
    try self.init(server: server, transport: URLSessionTransport())
  }

  init(server: URL, transport: any HTTPTransport) throws {
    policy = try EndpointPolicy(server: server)
    self.transport = transport
  }

  public func read(
    disallowsCellular: Bool, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Data {
    try await read(
      path: "config.json", limit: Self.maximumResponseBytes, disallowsCellular: disallowsCellular,
      requireCurrent: requireCurrent)
  }

  public func workflowIsReady(
    disallowsCellular: Bool, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Bool {
    let body = try await read(
      path: "_workflow/api/healthz", limit: 8 * 1_024, disallowsCellular: disallowsCellular,
      requireCurrent: requireCurrent)
    guard let health = try? JSONDecoder().decode(WorkflowHealth.self, from: body) else {
      return false
    }
    return health.service == "document-workflow" && health.apiVersion == 1 && health.ready
      && !health.instance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private struct WorkflowHealth: Decodable {
    let service: String
    let apiVersion: Int
    let ready: Bool
    let instance: String
  }

  private func read(
    path: String, limit: Int, disallowsCellular: Bool,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Data {
    let endpoint = policy.server.appendingPathComponent(path, isDirectory: false)
    try policy.sameOrigin(endpoint)
    var request = URLRequest(
      url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.allowsCellularAccess = !disallowsCellular
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

    let scoped = ScopedReadTransport(
      base: transport, requireCurrent: requireCurrent, requireExactResponseURL: true)
    let response = try await scoped.send(request, maximumResponseBytes: limit)
    guard response.status == 200, response.contentRange == nil, !response.body.isEmpty else {
      throw CloudError.invalidResponse
    }
    guard response.body.count <= limit else { throw CloudError.responseTooLarge }
    return response.body
  }
}
