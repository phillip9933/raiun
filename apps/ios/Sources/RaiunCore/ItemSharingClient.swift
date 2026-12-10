import Foundation

/// Read-only OCS sharing metadata for an item or the selected account.
public struct ItemSharingClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport
  static let maximumCapabilityBytes = 1_024 * 1_024
  static let maximumShareBytes = 4 * 1_024 * 1_024
  private static let sharesPath = "ocs/v2.php/apps/files_sharing/api/v1/shares"

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func capabilities(credential: AccessCredential) async throws -> ItemSharingCapabilities {
    let response = try await capabilityResponse(credential: credential)
    return try ItemSharingParser.capabilities(response)
  }

  func capabilityResponse(credential: AccessCredential) async throws -> HTTPResponse {
    try Task.checkCancellation()
    guard !account.id.isEmpty else { throw CloudError.invalidEndpoint }
    let request = try request(
      path: "ocs/v1.php/cloud/capabilities", query: [], credential: credential)
    return try await execute(request, maximumBytes: Self.maximumCapabilityBytes)
  }

  public func accountInventory(
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> AccountShareInventory {
    try Task.checkCancellation()
    try await requireCurrent()
    let capability = try await capabilities(credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    guard capability.sharingEnabled else { throw ItemSharingError.unsupported }
    let request = try request(path: Self.sharesPath, query: [], credential: credential)
    let response = try await execute(request, maximumBytes: Self.maximumShareBytes)
    let rows = try ItemSharingParser.inventoryRows(
      response, accountID: account.id, server: account.server)
    try await requireCurrent()
    try Task.checkCancellation()
    return AccountShareInventory(accountID: account.id, server: account.server, rows: rows)
  }

  /// Revalidates a selected row against one complete, current account inventory.
  /// The opaque share and resource identifiers never leave RaiunCore.
  public func accountInventoryDetails(
    for row: AccountShareInventoryRow, in inventory: AccountShareInventory,
    credential: AccessCredential,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> AccountShareInventoryDetails {
    guard let identity = row.exactIdentity,
      Data(inventory.accountID.utf8) == identity.accountID,
      Data(inventory.server.absoluteString.utf8) == identity.server,
      Data(account.id.utf8) == identity.accountID,
      Data(account.server.absoluteString.utf8) == identity.server,
      inventory.rows.contains(where: { $0.id == row.id && $0.exactIdentity == identity })
    else { throw ItemSharingError.inventoryRowUnavailable }

    try Task.checkCancellation()
    try await requireCurrent()
    let refreshed = try await accountInventory(
      credential: credential, requireCurrent: requireCurrent)
    try await requireCurrent()
    guard Data(refreshed.accountID.utf8) == identity.accountID,
      Data(refreshed.server.absoluteString.utf8) == identity.server
    else { throw ItemSharingError.inventoryRowUnavailable }

    let matches = refreshed.rows.filter { $0.exactIdentity == identity }
    guard matches.count == 1, let verified = matches.first else {
      throw ItemSharingError.inventoryRowUnavailable
    }
    try Task.checkCancellation()
    let displayRow = AccountShareInventoryRow(
      id: verified.id, kind: verified.kind, path: verified.path,
      recipientName: verified.recipientName, label: verified.label,
      expiration: verified.expiration, exactIdentity: nil, verifiedPermissions: .unspecified)
    return AccountShareInventoryDetails(row: displayRow, permissions: verified.verifiedPermissions)
  }

  public func inspect(_ item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> ItemSharingInspection
  {
    try Task.checkCancellation()
    guard !account.id.isEmpty, !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      item.id.utf8.count <= 4_096,
      !item.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidEndpoint }
    guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    try EndpointPolicy(server: account.server).resource(
      item.url, in: space.davRoot, allowRoot: false)
    let capability = try await capabilities(credential: credential)
    try Task.checkCancellation()
    guard capability.sharingEnabled else { throw ItemSharingError.unsupported }
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: item.id, url: item.url,
      name: item.name, isFolder: item.isFolder)
    let location = try await SearchHydrator(account: account, transport: transport)
      .resolve(locator, credential: credential)
    try Task.checkCancellation()
    // OCS calls the opaque resource reference "space". It is not a drive/Space ID.
    let request = try request(
      path: Self.sharesPath,
      query: [URLQueryItem(name: "space", value: location.item.id)], credential: credential)
    let response = try await execute(request, maximumBytes: Self.maximumShareBytes)
    let rows = try ItemSharingParser.rows(response, resourceID: location.item.id)
    try Task.checkCancellation()
    return ItemSharingInspection(
      accountID: account.id, server: account.server, item: location.item, space: location.space,
      capabilities: capability, rows: rows)
  }

  private func request(path: String, query: [URLQueryItem], credential: AccessCredential) throws
    -> URLRequest
  {
    let policy = try EndpointPolicy(server: account.server)
    guard
      var parts = URLComponents(
        url: account.server.appendingPathComponent(path), resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    parts.queryItems = [URLQueryItem(name: "format", value: "json")] + query
    // OCS uses form-style query decoding; a literal plus in an opaque ID must
    // survive that decoding rather than become a space.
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
    return request
  }

  private func execute(_ request: URLRequest, maximumBytes: Int) async throws -> HTTPResponse {
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: maximumBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    return response
  }
}
