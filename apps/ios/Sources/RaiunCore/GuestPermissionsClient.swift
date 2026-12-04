import Foundation

/// No credentials are acquired or stored. Callers must retain account/lifetime admission.
public struct GuestPermissionsClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport
  private let permissionsTransport: any HTTPTransport

  public init(
    account: CloudAccount, transport: any HTTPTransport = URLSessionTransport(),
    permissionsTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    self.transport = transport
    self.permissionsTransport =
      permissionsTransport ?? GuestPermissionsTransport(server: account.server)
  }

  public func list(for item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> GuestPermissionsListing
  {
    let inspection = try await inspect(for: item, in: space, credential: credential)
    return inspection.listing
  }

  // The create preflight needs the same response's action advertisement, not a second GET.
  func inspect(for item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> (listing: GuestPermissionsListing, response: HTTPResponse)
  {
    try Task.checkCancellation()
    guard !account.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      account.id.utf8.count <= 4_096,
      !account.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(item.url, in: space.davRoot, allowRoot: false)
    guard !item.id.utf8.elementsEqual(space.rootItemID.utf8) else {
      throw CloudError.invalidEndpoint
    }
    guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    _ = try GuestPermissionsEndpoint(server: account.server, driveID: space.id, itemID: item.id)
    let capabilities = try await ItemSharingClient(account: account, transport: transport)
      .capabilities(credential: credential)
    try Task.checkCancellation()
    guard capabilities.guestInvitationsEnabled else { throw ItemSharingError.unsupported }
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: item.id, url: item.url,
      name: item.name, isFolder: item.isFolder)
    let checked = try await SearchHydrator(account: account, transport: transport)
      .resolve(locator, credential: credential)
    try Task.checkCancellation()
    let endpoint = try GuestPermissionsEndpoint(
      server: account.server, driveID: checked.space.id, itemID: checked.item.id)
    var request = URLRequest(url: endpoint.url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try GuestPermissionsEndpoint.admit(request, server: account.server)
    let response: HTTPResponse
    do {
      try Task.checkCancellation()
      response = try await permissionsTransport.send(
        request, maximumResponseBytes: GuestPermissionsParser.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    let parsed = try GuestPermissionsParser.parse(response)
    try Task.checkCancellation()
    let listing = GuestPermissionsListing(
      accountID: account.id, server: account.server, space: checked.space, item: checked.item,
      guests: parsed.guests, roles: parsed.roles)
    return (listing, response)
  }
}
