import Foundation

public enum ServerDocumentAppError: Error, Equatable, Sendable, LocalizedError {
  case unsupported, staleSelection, outcomeUncertain

  public var errorDescription: String? {
    switch self {
    case .unsupported:
      "This server does not offer browser document apps for Raiun."
    case .staleSelection:
      "This app choice or file changed. Close the chooser and check again."
    case .outcomeUncertain:
      "The server may have prepared a browser session. Check the apps again before reopening."
    }
  }
}

public struct ServerDocumentApp: Identifiable, Sendable {
  public let name: String
  public let mediaType: String
  public let isDefault: Bool
  public var id: Data { Data(mediaType.utf8) + Data([0]) + Data(name.utf8) }

  fileprivate func matches(_ other: Self) -> Bool { id == other.id }
}

/// Available choices are bound to one captured file. Selection also requires
/// a fresh registry and ordinary-file check before requesting a browser grant.
public struct ServerDocumentAppCatalog: Sendable {
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let item: CloudItem
  public let choices: [ServerDocumentApp]
  fileprivate let endpoints: ServerDocumentAppEndpoints
}

public struct ServerDocumentAppsClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func list(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> ServerDocumentAppCatalog {
    try Task.checkCancellation()
    guard !account.id.isEmpty, !item.isFolder, !item.isEncryptedBoundary,
      ServerDocumentAppWire.validLabel(item.id, maximum: 4_096)
    else { throw CloudError.invalidEndpoint }
    try EndpointPolicy(server: account.server).resource(
      item.url, in: space.davRoot, allowRoot: false)
    let capability = try await ItemSharingClient(account: account, transport: transport)
      .capabilityResponse(credential: credential)
    let endpoints = try ServerDocumentAppWire.endpoints(capability, server: account.server)
    // The v9 registry is public. It never receives the account credential or cookies.
    let request = Self.request(endpoints.list, method: "GET")
    let response = try await send(request, maximumBytes: ServerDocumentAppWire.maximumRegistryBytes)
    let choices = try ServerDocumentAppWire.choices(response, filename: item.name)
    try Task.checkCancellation()
    return ServerDocumentAppCatalog(
      accountID: account.id, server: account.server, space: space, item: item,
      choices: choices, endpoints: endpoints)
  }

  /// The returned HTTPS address is for one externally opened browser request.
  /// The server chooses view or edit permissions. App callers own scene,
  /// account, explicit user confirmation and immediate handoff.
  public func prepareBrowserOpen(
    _ choice: ServerDocumentApp, from captured: ServerDocumentAppCatalog,
    credential: AccessCredential
  ) async throws -> URL {
    try Task.checkCancellation()
    guard captured.accountID.utf8.elementsEqual(account.id.utf8),
      captured.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      captured.choices.contains(where: choice.matches)
    else { throw ServerDocumentAppError.staleSelection }
    let fresh = try await list(for: captured.item, in: captured.space, credential: credential)
    guard fresh.endpoints == captured.endpoints, fresh.choices.contains(where: choice.matches)
    else { throw ServerDocumentAppError.staleSelection }
    try await OpenCloudClient(account: account, transport: transport)
      .checkOrdinaryDocumentAppItem(captured.item, in: captured.space, credential: credential)
    var request = Self.request(fresh.endpoints.open, method: "POST")
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = try ServerDocumentAppWire.openBody(id: captured.item.id, app: choice.name)
    try Task.checkCancellation()
    do {
      let response = try await send(request, maximumBytes: ServerDocumentAppWire.maximumLaunchBytes)
      let url = try ServerDocumentAppWire.browserURL(response, server: account.server)
      try Task.checkCancellation()
      return url
    } catch {
      // The server can prepare an editor session before returning its browser URI.
      throw ServerDocumentAppError.outcomeUncertain
    }
  }

  private static func request(_ url: URL, method: String) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    return request
  }

  private func send(_ request: URLRequest, maximumBytes: Int) async throws -> HTTPResponse {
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
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    return response
  }
}
