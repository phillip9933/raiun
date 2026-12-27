import Foundation

public enum CompanionNotesError: Error, Equatable, Sendable {
  case invalidDraft
  case saveUncertain
}

public struct CompanionNoteSummary: Decodable, Identifiable, Sendable {
  public let id: Int64
  public let title: String
  public let category: String
  public let favorite: Bool

  fileprivate var isValid: Bool {
    id > 0 && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && title.utf8.count <= 1_024 && category.utf8.count <= 4_096
      && !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      && !category.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
  }
}

public struct CompanionNote: Decodable, Sendable {
  public let summary: CompanionNoteSummary
  public let content: String

  public init(from decoder: any Decoder) throws {
    summary = try CompanionNoteSummary(from: decoder)
    let values = try decoder.container(keyedBy: CodingKeys.self)
    content = try values.decode(String.self, forKey: .content)
    guard summary.isValid, CompanionNoteDraft.isValidContent(content) else {
      throw CloudError.invalidResponse
    }
  }

  private enum CodingKeys: String, CodingKey { case content }
}

public struct CompanionNoteDraft: Encodable, Identifiable, Sendable {
  public static let maximumContentBytes = 256 * 1_024
  public static let maximumNameBytes = 80

  public let id: UUID
  public let title: String
  public let category: String
  public let content: String

  public static func suggestedCopyTitle(for title: String) -> String {
    guard let suffix = title.range(of: #" - [0-9a-f]{24}\z"#, options: .regularExpression) else {
      return title
    }
    return String(title[..<suffix.lowerBound])
  }

  static func isGeneratedTitle(_ title: String) -> Bool {
    guard title.utf8.count <= maximumNameBytes + 27 else { return false }
    let name = suggestedCopyTitle(for: title)
    return !name.utf8.elementsEqual(title.utf8) && validName(name)
  }

  public static func isValidContent(_ content: String) -> Bool {
    content.utf8.count <= maximumContentBytes && !content.utf8.contains(0)
  }

  public static func prepare(
    title: String, category: String, content: String
  ) throws -> Self {
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let category = category.trimmingCharacters(in: .whitespacesAndNewlines)
    guard validName(title), category.isEmpty || validName(category), isValidContent(content)
    else { throw CompanionNotesError.invalidDraft }
    // The companion uses an unconditional file write. A fresh random name keeps a
    // new note separate from ordinary titles and from earlier save attempts.
    let suffix = (0..<12).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }
      .joined()
    return Self(id: UUID(), title: "\(title) - \(suffix)", category: category, content: content)
  }

  private static func validName(_ value: String) -> Bool {
    value.utf8.count <= maximumNameBytes && !value.hasPrefix(".") && !value.hasSuffix(".")
      && value.rangeOfCharacter(from: CharacterSet(charactersIn: "<>:\"|?*%")) == nil
      && (try? EndpointPolicy.validateName(value)) != nil
  }

  private enum CodingKeys: String, CodingKey { case title, category, content }
}

/// Native access to the OCApps Notes companion under the selected HTTPS installation.
public struct CompanionNotesClient: Sendable {
  private static let maximumResponseBytes = 2 * 1_024 * 1_024
  private static let maximumListCount = 1_000

  private let endpoint: URL
  private let policy: EndpointPolicy
  private let transport: any HTTPTransport
  private let disallowsCellular: Bool
  private let requireCurrent: @Sendable () async throws -> Void

  public init(
    server: URL, disallowsCellular: Bool,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws {
    try self.init(
      server: server, disallowsCellular: disallowsCellular, transport: URLSessionTransport(),
      requireCurrent: requireCurrent)
  }

  init(
    server: URL, disallowsCellular: Bool, transport: any HTTPTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws {
    policy = try EndpointPolicy(server: server)
    endpoint = server.appendingPathComponent(
      "index.php/apps/notes/api/v1/notes", isDirectory: false)
    try policy.sameOrigin(endpoint)
    self.transport = transport
    self.disallowsCellular = disallowsCellular
    self.requireCurrent = requireCurrent
  }

  public func list(credential: AccessCredential) async throws -> [CompanionNoteSummary] {
    try await list(credential: credential, forVerification: false)
  }

  private func list(credential: AccessCredential, forVerification: Bool) async throws
    -> [CompanionNoteSummary]
  {
    guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    parts.queryItems = [URLQueryItem(name: "exclude", value: "content")]
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    let response = try await send(try request(url, credential: credential))
    let notes = try decode([CompanionNoteSummary].self, response.body)
    guard notes.count <= Self.maximumListCount, notes.allSatisfy(\.isValid),
      Set(notes.map(\.id)).count == notes.count
    else { throw CloudError.invalidResponse }
    if forVerification, response.link != nil || notes.count == Self.maximumListCount {
      throw CompanionNotesError.saveUncertain
    }
    return notes
  }

  public func read(id: Int64, credential: AccessCredential) async throws -> CompanionNote {
    guard id > 0 else { throw CloudError.invalidEndpoint }
    let response = try await send(
      try request(endpoint.appendingPathComponent(String(id)), credential: credential))
    let note = try decode(CompanionNote.self, response.body)
    guard note.summary.id == id else { throw CloudError.invalidResponse }
    return note
  }

  public func create(
    _ draft: CompanionNoteDraft, credential: AccessCredential,
    beforeSend: @Sendable () async throws -> Void = {}
  ) async throws -> CompanionNote {
    var request = try request(endpoint, credential: credential)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body = try JSONEncoder().encode(draft)
    guard body.count <= Self.maximumResponseBytes else { throw CompanionNotesError.invalidDraft }
    request.httpBody = body
    try Task.checkCancellation()
    try await requireCurrent()
    try await beforeSend()
    do {
      let response = try await send(request)
      let created = try decode(CompanionNote.self, response.body)
      guard matches(created, draft) else { throw CompanionNotesError.saveUncertain }
      let confirmed = try await read(id: created.summary.id, credential: credential)
      guard matches(confirmed, draft) else { throw CompanionNotesError.saveUncertain }
      return confirmed
    } catch {
      // A malformed response, revoked scope or lost reply can follow a completed create.
      throw CompanionNotesError.saveUncertain
    }
  }

  public func verifyCreated(_ draft: CompanionNoteDraft, credential: AccessCredential) async throws
    -> Bool
  {
    try await verifyCreated(CompanionNoteSaveEvidence(draft: draft), credential: credential)
  }

  /// Read-only reconciliation requires exactly one candidate with the reviewed title
  /// and a matching fingerprint of its current title, category and contents.
  public func verifyCreated(
    _ evidence: CompanionNoteSaveEvidence, credential: AccessCredential
  ) async throws -> Bool {
    guard evidence.isValid else { throw CompanionNotesError.saveUncertain }
    let matches = try await list(credential: credential, forVerification: true).filter {
      $0.title.utf8.elementsEqual(evidence.title.utf8)
    }
    guard matches.count == 1, let match = matches.first else { return false }
    let found = try await read(id: match.id, credential: credential)
    return found.summary.category.utf8.elementsEqual(match.category.utf8)
      && evidence.verifies(found)
  }

  private func matches(_ note: CompanionNote, _ draft: CompanionNoteDraft) -> Bool {
    matchesMetadata(note.summary, draft)
      && note.content.utf8.elementsEqual(draft.content.utf8)
  }

  private func matchesMetadata(_ summary: CompanionNoteSummary, _ draft: CompanionNoteDraft) -> Bool
  {
    summary.title.utf8.elementsEqual(draft.title.utf8)
      && summary.category.utf8.elementsEqual(draft.category.utf8)
  }

  private func request(_ url: URL, credential: AccessCredential) throws -> URLRequest {
    try policy.sameOrigin(url, allowQuery: true)
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.allowsCellularAccess = !disallowsCellular
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    return request
  }

  private func send(_ request: URLRequest) async throws -> HTTPResponse {
    let scoped = ScopedReadTransport(
      base: transport, requireCurrent: requireCurrent, requireExactResponseURL: true)
    let response = try await scoped.send(request, maximumResponseBytes: Self.maximumResponseBytes)
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil, response.body.count <= Self.maximumResponseBytes else {
      throw CloudError.invalidResponse
    }
    return response
  }

  private func decode<Value: Decodable>(_ type: Value.Type, _ body: Data) throws -> Value {
    guard let value = try? JSONDecoder().decode(type, from: body) else {
      throw CloudError.invalidResponse
    }
    return value
  }
}
