import Foundation

/// Keeps one public ID for retries within a discovery session. Fresh discovery
/// must confirm the same server, issuer and endpoints before reusing that ID.
actor OIDCPublicClientRegistration {
  struct Client: Sendable {
    let id: String
    let acceptsRefresh: Bool
  }

  private let transport: any HTTPTransport
  private var cached: (binding: [Data], client: Client)?
  private var registering = false
  private static let maximumResponseBytes = 64 * 1_024
  private static let failed = OIDCDiscoveryError.clientIDRequired(
    dynamicRegistrationAvailable: true)

  init(transport: any HTTPTransport) {
    self.transport = transport
  }

  func resolve(
    endpoint: URL, server: URL, issuer: String, authorization: URL, token: URL,
    requestsRefreshToken: Bool
  ) async throws -> Client {
    try Task.checkCancellation()
    let binding =
      [
        server.absoluteString, issuer, authorization.absoluteString, token.absoluteString,
        endpoint.absoluteString, OIDCConfiguration.redirectURI.absoluteString,
      ].map { Data($0.utf8) } + [Data([requestsRefreshToken ? 1 : 0])]
    if let cached, cached.binding == binding { return cached.client }
    guard !registering else { throw Self.failed }
    registering = true
    defer { registering = false }
    let client = try await register(at: endpoint, requestsRefreshToken: requestsRefreshToken)
    try Task.checkCancellation()
    cached = (binding, client)
    return client
  }

  private func register(at endpoint: URL, requestsRefreshToken: Bool) async throws -> Client {
    try EndpointPolicy.validate(endpoint, allowQuery: true)
    var request = URLRequest(
      url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let grantTypes =
      requestsRefreshToken ? ["authorization_code", "refresh_token"] : ["authorization_code"]
    request.httpBody = try JSONEncoder().encode(RegistrationRequest(grantTypes: grantTypes))

    do {
      let response = try await transport.send(
        request, maximumResponseBytes: Self.maximumResponseBytes)
      try Task.checkCancellation()
      guard response.status == 201, response.body.count <= Self.maximumResponseBytes,
        response.url?.absoluteString.utf8.elementsEqual(endpoint.absoluteString.utf8) == true
      else { throw Self.failed }
      let metadata = try JSONDecoder().decode(RegistrationResponse.self, from: response.body)
      return try metadata.validatedClient(requestedGrantTypes: grantTypes)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // An incomplete or uncertain registration never retries automatically.
      try Task.checkCancellation()
      throw Self.failed
    }
  }

  private struct RegistrationRequest: Encodable {
    let clientName = "Raiun"
    let applicationType = "native"
    let redirectURIs = [OIDCConfiguration.redirectURI.absoluteString]
    let grantTypes: [String]
    let responseTypes = ["code"]
    let authenticationMethod = "none"

    enum CodingKeys: String, CodingKey {
      case clientName = "client_name"
      case applicationType = "application_type"
      case redirectURIs = "redirect_uris"
      case grantTypes = "grant_types"
      case responseTypes = "response_types"
      case authenticationMethod = "token_endpoint_auth_method"
    }
  }

  private struct RegistrationResponse: Decodable {
    let clientID: String
    let clientSecret: String?
    let applicationType: String?
    let redirectURIs: [String]
    let grantTypes: [String]
    let responseTypes: [String]
    let authenticationMethod: String

    enum CodingKeys: String, CodingKey {
      case clientID = "client_id"
      case clientSecret = "client_secret"
      case applicationType = "application_type"
      case redirectURIs = "redirect_uris"
      case grantTypes = "grant_types"
      case responseTypes = "response_types"
      case authenticationMethod = "token_endpoint_auth_method"
    }

    func validatedClient(requestedGrantTypes: [String]) throws -> Client {
      guard !clientID.isEmpty, clientID.utf8.count <= 4_096,
        clientID.utf8.allSatisfy({ (0x21...0x7e).contains($0) }),
        clientSecret?.isEmpty ?? true, applicationType.map({ $0 == "native" }) ?? true,
        redirectURIs.map({ Data($0.utf8) }) == [
          Data(OIDCConfiguration.redirectURI.absoluteString.utf8)
        ],
        authenticationMethod == "none", responseTypes == ["code"],
        Set(grantTypes).count == grantTypes.count, grantTypes.contains("authorization_code"),
        grantTypes.allSatisfy(requestedGrantTypes.contains)
      else { throw OIDCPublicClientRegistration.failed }
      return Client(id: clientID, acceptsRefresh: grantTypes.contains("refresh_token"))
    }
  }
}
