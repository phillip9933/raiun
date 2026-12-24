import Foundation

/// Read-only first-page internal recipient search for a freshly checked item.
/// No share is created and no recipient or credential is stored.
public struct RecipientSearchClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func search(
    query: String, for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> RecipientSearchPage {
    try Task.checkCancellation()
    let normalized = try Self.normalizedQuery(query)
    guard !account.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      account.id.utf8.count <= 4_096,
      !account.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidEndpoint }
    // General sharing support is sufficient. Public-link/guest flags and an
    // existing grantee's permissions do not determine caller authority.
    let inspection = try await ItemSharingClient(account: account, transport: transport)
      .inspect(item, in: space, credential: credential)
    try Task.checkCancellation()
    let context = RecipientSearchContext(
      id: UUID(), accountID: account.id, server: account.server, query: normalized,
      space: inspection.space, resourceID: inspection.item.id,
      itemURL: inspection.item.url, isFolder: inspection.item.isFolder)
    return try await searchDirectory(context: context, credential: credential, membersOnly: false)
  }

  static func normalizedQuery(_ query: String) throws -> String {
    let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard normalized.utf16.count >= 2, query.utf8.count <= 4_096,
      !query.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
    else { throw RecipientSearchError.invalidQuery }
    return normalized
  }

  func searchDirectory(
    context: RecipientSearchContext, credential: AccessCredential, membersOnly: Bool
  ) async throws -> RecipientSearchPage {
    let policy = try EndpointPolicy(server: account.server)
    let normalized = try Self.normalizedQuery(context.query)
    guard
      var parts = URLComponents(
        url: account.server.appendingPathComponent("ocs/v2.php/apps/files_sharing/api/v1/sharees"),
        resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    parts.queryItems = [
      URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "itemType", value: "file"),
      URLQueryItem(name: "search", value: normalized), URLQueryItem(name: "page", value: "1"),
      URLQueryItem(name: "perPage", value: "50"),
    ]
    parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(
      of: "+", with: "%2B")
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(
        request, maximumResponseBytes: RecipientSearchParser.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    return try RecipientSearchParser.parse(response, context: context, membersOnly: membersOnly)
  }
}
