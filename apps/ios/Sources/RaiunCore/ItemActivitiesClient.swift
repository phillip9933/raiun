import Foundation

public struct ItemActivity: Sendable, Equatable {
  public let id: String
  public let message: String
  public let recordedAt: Date
  public var key: Data { Data(id.utf8) }
}

public enum ItemActivitiesError: LocalizedError, Equatable, Sendable {
  case unavailable

  public var errorDescription: String? {
    "Activity is unavailable for this item."
  }
}

/// Reads the bounded, item-scoped Libre Graph feed using ordinary DAV identity.
public struct ItemActivitiesClient: Sendable {
  private static let maximumBytes = 2 * 1_024 * 1_024
  private static let maximumRows = 200
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func list(for item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> [ItemActivity]
  {
    try Task.checkCancellation()
    guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    guard Self.isQueryID(item.id) else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: account.server)
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: item.id, url: item.url,
      name: item.name, isFolder: item.isFolder)
    let checked = try await SearchHydrator(account: account, transport: transport)
      .resolve(locator, credential: credential)
    try Task.checkCancellation()
    let id = checked.item.id
    guard Self.isQueryID(id) else { throw CloudError.invalidEndpoint }
    let endpoint = account.server.appendingPathComponent(
      "graph/v1beta1/extensions/org.libregraph/activities")
    guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    parts.queryItems = [
      URLQueryItem(name: "kql", value: "itemid:\(id) AND limit:200 AND sort:desc")
    ]
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    if [404, 405, 501].contains(response.status) { throw ItemActivitiesError.unavailable }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    return try Self.parse(response.body)
  }

  /// The ID is interpolated into KQL as well as encoded into an HTTP query.
  private static func isQueryID(_ id: String) -> Bool {
    let extra = Set("!$._~-".utf8)
    return (1...1_024).contains(id.utf8.count)
      && id.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
          || extra.contains($0)
      }
  }

  static func parse(_ data: Data) throws -> [ItemActivity] {
    guard data.count <= maximumBytes else { throw CloudError.responseTooLarge }
    let envelope: Envelope
    do { envelope = try JSONDecoder().decode(Envelope.self, from: data) } catch {
      throw CloudError.invalidResponse
    }
    guard envelope.value.count <= maximumRows else { throw CloudError.invalidResponse }
    let timestamp = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions.insert(.withFractionalSeconds)
    let tokens = try NSRegularExpression(pattern: #"\{([^{}]+)\}"#)
    var ids = Set<Data>()
    let activities = try envelope.value.map { row in
      try Task.checkCancellation()
      guard !row.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        row.id.utf8.count <= 1_024, ids.insert(Data(row.id.utf8)).inserted,
        row.times.recordedTime.utf8.count <= 64,
        let date = fractional.date(from: row.times.recordedTime)
          ?? timestamp.date(from: row.times.recordedTime)
      else { throw CloudError.invalidResponse }
      return ItemActivity(
        id: row.id, message: try render(row.template, tokens: tokens), recordedAt: date)
    }
    return activities.sorted {
      $0.recordedAt == $1.recordedAt
        ? $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
        : $0.recordedAt > $1.recordedAt
    }
  }

  private static func render(_ template: Template, tokens: NSRegularExpression) throws -> String {
    let message = template.message
    let variables = template.variables ?? [:]
    guard message.utf8.count <= 4_096,
      !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, variables.count <= 64
    else { throw CloudError.invalidResponse }
    var result = ""
    var previous = message.startIndex
    let fullMessage = NSRange(message.startIndex..<message.endIndex, in: message)
    for match in tokens.matches(in: message, range: fullMessage) {
      guard let full = Range(match.range, in: message),
        let name = Range(match.range(at: 1), in: message)
      else { throw CloudError.invalidResponse }
      let key = String(message[name])
      result += message[previous..<full.lowerBound]
      // The OpenCloud token variable can contain a live public-link token.
      result +=
        key.lowercased() == "token"
        ? "•••" : variables[key]?.label ?? String(message[full])
      guard result.utf8.count <= 8_192 else { throw CloudError.invalidResponse }
      previous = full.upperBound
    }
    result += message[previous...]
    guard result.utf8.count <= 8_192 else { throw CloudError.invalidResponse }
    return result
  }

  private struct Envelope: Decodable {
    let value: [Row]
  }

  private struct Row: Decodable {
    struct Times: Decodable { let recordedTime: String }
    let id: String
    let times: Times
    let template: Template
  }

  private struct Template: Decodable {
    struct Variable: Decodable {
      let displayName: String?
      let name: String?

      var label: String? {
        [displayName, name].compactMap { $0 }.first {
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
      }
    }
    let message: String
    let variables: [String: Variable]?
  }
}
