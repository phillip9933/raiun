import Foundation

/// A canonical Graph directory result tied to the Space and search that produced it.
public struct SpaceMemberInviteRecipient: Sendable {
  public let id: String
  public let name: String
  public let kind: SpaceMember.Kind
  public var key: Data {
    Data([kind == .user ? 0 : 1]) + Data(id.utf8)
  }

  public static func selectable(_ recipients: [Self]) -> [Self] {
    let names = Dictionary(grouping: recipients, by: { SpaceMemberInvitation.visibleName($0.name) })
    return recipients.filter { recipient in
      names[SpaceMemberInvitation.visibleName(recipient.name)]?.count == 1
        && !recipient.name.utf8.elementsEqual(recipient.id.utf8)
    }
  }

  let accountID: String
  let server: URL
  let space: CloudSpace
  let query: String

  fileprivate init(
    id: String, name: String, kind: SpaceMember.Kind, account: CloudAccount,
    space: CloudSpace, query: String
  ) {
    self.id = id
    self.name = name
    self.kind = kind
    accountID = account.id
    server = account.server
    self.space = space
    self.query = query
  }
}

/// Reads one bounded result set from the authenticated Graph user or group directory.
public struct SpaceMemberInviteDirectoryClient: Sendable {
  static let maximumBytes = 256 * 1_024
  private static let maximumRows = 100

  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func search(
    query: String, kind: SpaceMember.Kind, in listing: SpaceMembersListing,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> [SpaceMemberInviteRecipient] {
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(listing.space.davRoot)
    guard listing.accountID.utf8.elementsEqual(account.id.utf8),
      listing.server?.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8) == true,
      listing.space.isProject == true,
      SpaceMembersParser.validText(listing.space.id, maximum: 4_096),
      SpaceMembersParser.validText(listing.space.rootItemID, maximum: 4_096),
      listing.allowedActions?.contains(where: {
        $0.utf8.elementsEqual(SpaceMembersListing.inviteAction.utf8)
      })
        == true
    else { throw CloudError.invalidEndpoint }

    let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard normalized.utf16.count >= 2, query.utf8.count <= 256,
      !query.contains("\""), !query.contains("\\"),
      !query.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
    else { throw RecipientSearchError.invalidQuery }

    let collectionPath = kind == .user ? "graph/v1.0/users" : "graph/v1.0/groups"
    guard
      var parts = URLComponents(
        url: account.server.appendingPathComponent(collectionPath), resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    // Quote the normalized term as one OData phrase. The query value cannot inject operators.
    parts.queryItems = [URLQueryItem(name: "$search", value: "\"\(normalized)\"")]
    parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(
      of: "+", with: "%2B")
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")

    try await requireCurrent()
    try Task.checkCancellation()
    let response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    guard response.body.count <= Self.maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }

    return try recipients(from: response.body, kind: kind, space: listing.space, query: normalized)
  }

  /// Repeats the original search and accepts only the exact same named directory identity.
  public func revalidate(
    _ result: SpaceMemberInviteRecipient, in listing: SpaceMembersListing,
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void
  ) async throws -> SpaceMemberInviteRecipient? {
    guard result.accountID.utf8.elementsEqual(account.id.utf8),
      result.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      result.space.sameInvitationScope(listing.space)
    else { return nil }
    let current = try await search(
      query: result.query, kind: result.kind, in: listing, credential: credential,
      requireCurrent: requireCurrent)
    return SpaceMemberInviteRecipient.selectable(current).first {
      $0.key == result.key && $0.name.utf8.elementsEqual(result.name.utf8)
    }
  }

  private func recipients(
    from body: Data, kind: SpaceMember.Kind, space: CloudSpace, query: String
  ) throws -> [SpaceMemberInviteRecipient] {
    let collection: DirectoryCollection
    do {
      collection = try JSONDecoder().decode(DirectoryCollection.self, from: body)
    } catch { throw CloudError.invalidResponse }
    guard collection.rows.count <= Self.maximumRows else { throw CloudError.responseTooLarge }
    var ids = Set<Data>()
    var results = [SpaceMemberInviteRecipient]()
    for row in collection.rows {
      try Task.checkCancellation()
      guard SpaceMembersParser.validText(row.id, maximum: 4_096),
        ids.insert(Data(row.id.utf8)).inserted
      else { throw CloudError.invalidResponse }
      if kind == .user && row.userType?.utf8.elementsEqual("Member".utf8) != true { continue }
      guard SpaceMembersParser.validText(row.displayName, maximum: 4_096) else {
        throw CloudError.invalidResponse
      }
      results.append(
        SpaceMemberInviteRecipient(
          id: row.id, name: row.displayName, kind: kind, account: account, space: space,
          query: query))
    }
    return results
  }

  private struct DirectoryCollection: Decodable {
    let rows: [DirectoryRow]

    enum CodingKeys: String, CodingKey {
      case value
      case nextLink = "@odata.nextLink"
      case deltaLink = "@odata.deltaLink"
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      guard !fields.contains(.nextLink), !fields.contains(.deltaLink)
      else { throw CloudError.invalidResponse }
      rows = try fields.decode([DirectoryRow].self, forKey: .value)
    }
  }

  private struct DirectoryRow: Decodable {
    let id: String
    let displayName: String
    let userType: String?
  }
}
