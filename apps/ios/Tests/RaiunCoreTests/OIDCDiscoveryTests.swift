import Foundation
import XCTest

@testable import RaiunCore

private actor DiscoveryFixtureTransport: HTTPTransport {
  var responses: [HTTPResponse]
  var requests: [URLRequest] = []
  var limits: [Int] = []
  private let cancelAtRequest: Int?
  init(_ responses: [HTTPResponse], cancelAtRequest: Int? = nil) {
    self.responses = responses
    self.cancelAtRequest = cancelAtRequest
  }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    if requests.count == cancelAtRequest { withUnsafeCurrentTask { $0?.cancel() } }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }
  func recorded() -> [URLRequest] { requests }
  func responseLimits() -> [Int] { limits }
}

@MainActor
final class OIDCDiscoveryTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private let issuer = "https://identity.example.test/tenant"
  private let registrationURL = URL(string: "https://registration.example.test/public")!

  func testWebFingerIOSQueryPrefixAndSeparateProviderWithoutCredentials() async throws {
    let server = URL(string: "https://cloud.example.test/cloud%20prefix/")!
    let transport = try fixture(
      webFinger: webFinger(),
      provider: provider(extra: [
        "authorization_endpoint": "https://login.example.test/authorize?prompt=select_account",
        "token_endpoint": "https://tokens.example.test/token",
        "authorization_response_iss_parameter_supported": true,
      ]))
    let config = try await OIDCDiscovery(transport: transport).discover(server: server)
    XCTAssertEqual(config.server.absoluteString, "https://cloud.example.test/cloud%20prefix")
    XCTAssertEqual(config.issuer, issuer)
    XCTAssertEqual(config.authorizationEndpoint.host, "login.example.test")
    XCTAssertEqual(config.authorizationEndpoint.query, "prompt=select_account")
    XCTAssertEqual(config.tokenEndpoint.host, "tokens.example.test")
    XCTAssertEqual(config.clientID, "ios-client")
    XCTAssertEqual(config.clientIDSource, .advertised)
    XCTAssertTrue(config.authorizationResponseIssParameterSupported)
    XCTAssertEqual(OIDCConfiguration.redirectURI.absoluteString, "app.raiun.ios:/oauth")
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
    let url = try XCTUnwrap(requests[0].url)
    XCTAssertEqual(url.path, "/cloud prefix/.well-known/webfinger")
    let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    XCTAssertEqual(
      query.first { $0.name == "resource" }?.value, "https://cloud.example.test/cloud%20prefix")
    XCTAssertEqual(
      query.first { $0.name == "rel" }?.value, "http://openid.net/specs/connect/1.0/issuer")
    XCTAssertEqual(query.first { $0.name == "platform" }?.value, "ios")
    XCTAssertEqual(requests[1].url?.absoluteString, issuer + "/.well-known/openid-configuration")
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == nil
          && $0.value(forHTTPHeaderField: "Cookie") == nil
      })
    let limits = await transport.responseLimits()
    XCTAssertEqual(limits, [256 * 1_024, 256 * 1_024])
  }

  func testAdvertisedClientAndGroupedScopesOverrideAdministratorAndProvider() async throws {
    let metadata = webFinger(properties: [
      "http://opencloud.eu/ns/oidc/client_id": "advertised-client",
      "http://opencloud.eu/ns/oidc/scopes": [" openid  profile ", "opencloud token,with-comma"],
    ])
    let transport = try fixture(
      webFinger: metadata,
      provider: dynamicProvider(extra: ["scopes_supported": false]))
    let config = try await OIDCDiscovery(transport: transport).discover(
      server: server, administratorClientID: "admin-client")
    XCTAssertEqual(config.clientID, "advertised-client")
    XCTAssertEqual(config.scopes, ["openid", "profile", "opencloud", "token,with-comma"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
  }

  func testWebFinger404UsesServerIssuerAndExplicitAdministratorClient() async throws {
    let transport = DiscoveryFixtureTransport([
      HTTPResponse(status: 404, body: Data()),
      try response(
        provider(extra: [
          "issuer": server.absoluteString,
          "scopes_supported": ["openid", "custom,scope"],
        ])),
    ])
    let config = try await OIDCDiscovery(transport: transport).discover(
      server: server, administratorClientID: "admin-ios")
    XCTAssertEqual(config.issuer, server.absoluteString)
    XCTAssertEqual(config.clientIDSource, .administrator)
    XCTAssertEqual(config.scopes, ["openid", "custom,scope"])
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests[1].url?.absoluteString, "https://cloud.example.test/.well-known/openid-configuration"
    )
  }

  func testNoRegistrationEndpointRequiresAdministratorClient() async throws {
    let transport = try fixture(
      webFinger: webFinger(properties: [:]), provider: provider())
    do {
      _ = try await OIDCDiscovery(transport: transport).discover(server: server)
      XCTFail("Missing iOS client ID accepted")
    } catch {
      XCTAssertEqual(
        error as? OIDCDiscoveryError, .clientIDRequired(dynamicRegistrationAvailable: false))
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.count == 2 && requests.allSatisfy { $0.httpMethod == "GET" })
  }

  func testPublicRegistrationSendsOnlyNativeAuthorizationCodeMetadataAndReusesExactClient()
    async throws
  {
    let documents = try dynamicDocuments()
    let transport = DiscoveryFixtureTransport(
      documents + [try registrationResponse()] + documents)
    let discovery = OIDCDiscovery(transport: transport)
    let first = try await discovery.discover(server: server)
    let retry = try await discovery.discover(server: server)
    XCTAssertEqual(first, retry)
    XCTAssertEqual(first.clientIDSource, .dynamic)
    XCTAssertEqual(first.clientID, "registered-ios-client")
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST", "GET", "GET"])
    let post = requests[2]
    XCTAssertEqual(post.url, registrationURL)
    XCTAssertEqual(post.value(forHTTPHeaderField: "Content-Type"), "application/json")
    XCTAssertNil(post.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(post.value(forHTTPHeaderField: "Cookie"))
    XCTAssertFalse(post.httpShouldHandleCookies)
    let encoded = try XCTUnwrap(post.httpBody)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertEqual(
      Set(object.keys),
      [
        "client_name", "application_type", "redirect_uris", "grant_types", "response_types",
        "token_endpoint_auth_method",
      ])
    XCTAssertEqual(object["client_name"] as? String, "Raiun")
    XCTAssertEqual(object["application_type"] as? String, "native")
    XCTAssertEqual(object["redirect_uris"] as? [String], ["app.raiun.ios:/oauth"])
    XCTAssertEqual(object["grant_types"] as? [String], ["authorization_code", "refresh_token"])
    XCTAssertEqual(object["response_types"] as? [String], ["code"])
    XCTAssertEqual(object["token_endpoint_auth_method"] as? String, "none")
    let limits = await transport.responseLimits()
    XCTAssertEqual(limits[2], 64 * 1_024)
  }

  func testChangedServerOrProviderEndpointRequiresSeparateRegistration() async throws {
    let changedRegistration = URL(string: "https://registration.example.test/new")!
    let ordinary = try dynamicDocuments()
    let newToken = try dynamicDocuments(
      extra: ["token_endpoint": "https://identity.example.test/token-v2"])
    let newRegistration = try dynamicDocuments(
      extra: ["registration_endpoint": changedRegistration.absoluteString])
    let transport = DiscoveryFixtureTransport(
      ordinary + [try registrationResponse(extra: ["client_id": "first"])]
        + ordinary + [try registrationResponse(extra: ["client_id": "other-server"])]
        + newToken + [try registrationResponse(extra: ["client_id": "other-token"])]
        + newRegistration
        + [
          try registrationResponse(
            extra: ["client_id": "other-registration"], at: changedRegistration)
        ])
    let discovery = OIDCDiscovery(transport: transport)
    let otherServer = URL(string: "https://other-cloud.example.test")!
    let first = try await discovery.discover(server: server)
    let second = try await discovery.discover(server: otherServer)
    let third = try await discovery.discover(server: otherServer)
    let fourth = try await discovery.discover(server: otherServer)
    XCTAssertEqual(
      [first, second, third, fourth].map(\.clientID),
      ["first", "other-server", "other-token", "other-registration"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 4)
  }

  func testOmittedGrantTypesDoNotOptInToRefreshOrReuseRefreshClient() async throws {
    let refresh = try dynamicDocuments()
    let documents = try [
      response(webFinger(properties: [:])),
      response(
        provider(extra: [
          "registration_endpoint": registrationURL.absoluteString,
          "scopes_supported": ["openid", "profile", "offline_access"],
        ])),
    ]
    let transport = DiscoveryFixtureTransport(
      refresh + [try registrationResponse()] + documents + [
        try registrationResponse(extra: [
          "client_id": "code-only", "grant_types": ["authorization_code"],
        ])
      ])
    let discovery = OIDCDiscovery(transport: transport)
    _ = try await discovery.discover(server: server)
    let configuration = try await discovery.discover(server: server)
    XCTAssertEqual(configuration.clientID, "code-only")
    XCTAssertEqual(configuration.scopes, ["openid", "profile"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 2)
    let body = try XCTUnwrap(requests.last?.httpBody)
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    XCTAssertEqual(payload["grant_types"] as? [String], ["authorization_code"])
  }

  func testReducedRegistrationGrantsStayReducedWhenThePublicIDIsReused() async throws {
    let documents = try dynamicDocuments(extra: ["scopes_supported": ["openid", "offline_access"]])
    let transport = DiscoveryFixtureTransport(
      documents + [try registrationResponse(extra: ["grant_types": ["authorization_code"]])]
        + documents)
    let discovery = OIDCDiscovery(transport: transport)
    for _ in 0..<2 {
      let configuration = try await discovery.discover(server: server)
      XCTAssertEqual(configuration.scopes, ["openid"])
      XCTAssertEqual(configuration.clientID, "registered-ios-client")
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
  }

  func testPublicRegistrationUsesOnlyAdvertisedGrantTypes() async throws {
    let documents = try dynamicDocuments(extra: ["grant_types_supported": ["authorization_code"]])
    let transport = DiscoveryFixtureTransport(
      documents + [try registrationResponse(extra: ["grant_types": ["authorization_code"]])])
    let configuration = try await OIDCDiscovery(transport: transport).discover(server: server)
    XCTAssertEqual(configuration.clientIDSource, .dynamic)
    let requests = await transport.recorded()
    let post = try XCTUnwrap(requests.last)
    XCTAssertEqual(post.httpMethod, "POST")
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(post.httpBody)) as? [String: Any])
    XCTAssertEqual(object["grant_types"] as? [String], ["authorization_code"])

    let unexpectedGrant = DiscoveryFixtureTransport(documents + [try registrationResponse()])
    await assertRegistrationRefused(OIDCDiscovery(transport: unexpectedGrant))
  }

  func testDeniedRegistrationOffersManualFallbackWithoutRepeatingPOST() async throws {
    let documents = try dynamicDocuments()
    let transport = DiscoveryFixtureTransport(
      documents + [HTTPResponse(status: 401, body: Data(), url: registrationURL)] + documents)
    let discovery = OIDCDiscovery(transport: transport)
    await assertRegistrationRefused(discovery)
    let manual = try await discovery.discover(server: server, administratorClientID: "manual-ios")
    XCTAssertEqual(manual.clientID, "manual-ios")
    XCTAssertEqual(manual.clientIDSource, .administrator)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST", "GET", "GET"])
  }

  func testCancellationDoesNotUseLateRegistrationResponseOrCacheIt() async throws {
    let documents = try dynamicDocuments()
    let transport = DiscoveryFixtureTransport(
      documents + [try registrationResponse(extra: ["client_id": "late"])]
        + documents + [try registrationResponse()], cancelAtRequest: 3)
    let discovery = OIDCDiscovery(transport: transport)
    let task = Task { try await discovery.discover(server: server) }
    do {
      _ = try await task.value
      XCTFail("Cancelled registration was accepted")
    } catch { XCTAssertTrue(error is CancellationError) }
    let retry = try await discovery.discover(server: server)
    XCTAssertEqual(retry.clientID, "registered-ios-client")
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 2)
  }

  func testRegistrationRefusesInvalidResponseStatusEndpointAndMetadata() async throws {
    let malformed: [[String: Any]] = [
      ["client_id": "bad\nvalue"], ["client_id": 123], ["client_id": ""],
      ["client_id": String(repeating: "a", count: 4_097)],
      ["client_secret": "unexpected-synthetic-secret"],
      ["redirect_uris": ["app.raiun.ios:/oauth", "https://example.test/callback"]],
      ["redirect_uris": ["app.raiun.ios:/%6fauth"]],
      ["grant_types": ["refresh_token"]], ["grant_types": ["authorization_code", "implicit"]],
      ["grant_types": ["authorization_code", "authorization_code"]],
      ["response_types": ["code", "token"]], ["token_endpoint_auth_method": "client_secret_basic"],
      ["application_type": "web"],
    ]
    let documents = try dynamicDocuments()
    let wrongURL = URL(string: "https://other.example.test/register")!
    let responses =
      try malformed.map { try registrationResponse(extra: $0) } + [
        registrationResponse(at: wrongURL), registrationResponse(status: 200),
        HTTPResponse(status: 201, body: Data(repeating: 0, count: 65_537), url: registrationURL),
      ]
    for response in responses {
      let transport = DiscoveryFixtureTransport(documents + [response])
      await assertRegistrationRefused(OIDCDiscovery(transport: transport))
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST"])
    }
  }

  func testInvalidDiscoveryDoesNotRegister() async throws {
    for extra in [
      ["issuer": "https://identity.example.test/mismatch"],
      ["authorization_endpoint": "https://identity.example.test/authorize?client_id=injected"],
      ["grant_types_supported": ["implicit"]],
      ["scopes_supported": [7]],
    ] as [[String: Any]] {
      let transport = DiscoveryFixtureTransport(try dynamicDocuments(extra: extra))
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Malformed discovery was accepted")
      } catch { XCTAssertTrue(error is OIDCDiscoveryError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    }
  }

  func testExactIssuerMatchRejectsNormalizedEquivalentSpelling() async throws {
    for returned in [
      issuer + "/", issuer.replacingOccurrences(of: "identity", with: "IDENTITY"),
      issuer.replacingOccurrences(of: "/tenant", with: ":443/tenant"), "https://other.example.test",
    ] {
      let transport = try fixture(
        webFinger: webFinger(), provider: provider(extra: ["issuer": returned]))
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Mismatched issuer accepted")
      } catch { XCTAssertEqual(error as? OIDCDiscoveryError, .issuerMismatch) }
    }
  }

  func testExactIssuerMatchRejectsDifferentUnicodeRepresentation() async throws {
    let expectedIssuer = "https://identity.example.test/caf\u{00e9}"
    let differentIssuer = "https://identity.example.test/cafe\u{0301}"
    let webFinger: [String: Any] = [
      "links": [["rel": "http://openid.net/specs/connect/1.0/issuer", "href": expectedIssuer]],
      "properties": clientProperties(),
    ]
    let matching = try fixture(
      webFinger: webFinger, provider: provider(extra: ["issuer": expectedIssuer]))
    let configuration = try await OIDCDiscovery(transport: matching).discover(server: server)
    XCTAssertTrue(configuration.issuer.utf8.elementsEqual(expectedIssuer.utf8))

    let mismatched = try fixture(
      webFinger: webFinger, provider: provider(extra: ["issuer": differentIssuer]))
    do {
      _ = try await OIDCDiscovery(transport: mismatched).discover(server: server)
      XCTFail("Differently spelled issuer accepted")
    } catch { XCTAssertEqual(error as? OIDCDiscoveryError, .issuerMismatch) }
  }

  func testStandardIssuerPrecedesLegacyButDuplicateSelectedLinksFailClosed() async throws {
    let legacy = [
      "rel": "http://opencloud.eu/ns/oidc/issuer", "href": "https://legacy.example.test",
    ]
    let standard = ["rel": "http://openid.net/specs/connect/1.0/issuer", "href": issuer]
    let preferred = try fixture(
      webFinger: ["links": [legacy, standard], "properties": clientProperties()],
      provider: provider())
    let preferredConfiguration = try await OIDCDiscovery(transport: preferred).discover(
      server: server)
    XCTAssertEqual(preferredConfiguration.issuer, issuer)
    for links in [[standard, standard], [legacy, legacy]] {
      let transport = try fixture(
        webFinger: ["links": links, "properties": clientProperties()], provider: provider())
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Ambiguous issuer accepted")
      } catch { XCTAssertEqual(error as? OIDCDiscoveryError, .ambiguousIssuer) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testRejectsInsecureIssuerBeforeProviderRequest() async throws {
    for invalid in [
      "http://identity.example.test", "https://user@identity.example.test",
      "https://identity.example.test?query=1",
      "https://identity.example.test#fragment", " https://identity.example.test",
    ] {
      let metadata: [String: Any] = [
        "links": [["rel": "http://openid.net/specs/connect/1.0/issuer", "href": invalid]],
        "properties": clientProperties(),
      ]
      let transport = try fixture(webFinger: metadata, provider: provider())
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Untrusted issuer accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testEndpointValidationRejectsInsecureAndCredentialBearingMetadata() async throws {
    for field in ["authorization_endpoint", "token_endpoint", "registration_endpoint"] {
      for value in [
        "http://identity.example.test/path", "https://user:secret@identity.example.test/path",
        "https://identity.example.test/path#fragment",
      ] {
        let transport = try fixture(
          webFinger: webFinger(), provider: provider(extra: [field: value]))
        do {
          _ = try await OIDCDiscovery(transport: transport).discover(server: server)
          XCTFail("Unsafe endpoint accepted")
        } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      }
    }
  }

  func testMalformedScopesClientIDsAndIssuerFlagsDoNotFallBack() async throws {
    let invalidProperties: [[String: Any]] = [
      ["http://opencloud.eu/ns/oidc/client_id": 7],
      ["http://opencloud.eu/ns/oidc/client_id": NSNull()],
      ["http://opencloud.eu/ns/oidc/client_id": ""],
      ["http://opencloud.eu/ns/oidc/scopes": "openid profile"],
      ["http://opencloud.eu/ns/oidc/scopes": ["openid", 7]],
      ["http://opencloud.eu/ns/oidc/scopes": ["bad\tscope"]],
    ]
    for properties in invalidProperties {
      let transport = try fixture(
        webFinger: webFinger(properties: properties), provider: provider())
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(
          server: server, administratorClientID: "fallback")
        XCTFail("Malformed advertised metadata accepted")
      } catch { XCTAssertEqual(error as? OIDCDiscoveryError, .invalidMetadata) }
    }
    let invalidFlags: [Any] = [NSNull(), "true", 1, []]
    for flag in invalidFlags {
      let transport = try fixture(
        webFinger: webFinger(),
        provider: provider(extra: ["authorization_response_iss_parameter_supported": flag]))
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Malformed issuer support flag accepted")
      } catch { XCTAssertEqual(error as? OIDCDiscoveryError, .invalidMetadata) }
    }
  }

  func testContradictoryOrMalformedFlowCapabilitiesAreRefused() async throws {
    let invalidCapabilities: [[String: Any]] = [
      ["response_types_supported": ["token"]], ["grant_types_supported": ["client_credentials"]],
      ["code_challenge_methods_supported": ["plain"]],
      ["code_challenge_methods_supported": NSNull()],
    ]
    for extra in invalidCapabilities {
      let transport = try fixture(webFinger: webFinger(), provider: provider(extra: extra))
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Unsupported flow accepted")
      } catch {
        XCTAssertTrue(
          error as? OIDCDiscoveryError == .unsupportedFlow
            || error as? OIDCDiscoveryError == .invalidMetadata)
      }
    }
  }

  func testProviderScopesAreTypedAndLegacyDefaultsAreExplicit() async throws {
    let absentScopes: [Any] = [NSNull(), [String]()]
    for scopes in absentScopes {
      let transport = try fixture(
        webFinger: webFinger(), provider: provider(extra: ["scopes_supported": scopes]))
      let config = try await OIDCDiscovery(transport: transport).discover(server: server)
      XCTAssertEqual(config.scopes, ["openid", "profile"])
      XCTAssertFalse(config.authorizationResponseIssParameterSupported)
    }
    let malformedScopes: [Any] = ["openid", ["bad scope"], ["openid", 7]]
    for scopes in malformedScopes {
      let transport = try fixture(
        webFinger: webFinger(), provider: provider(extra: ["scopes_supported": scopes]))
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Invalid selected provider scopes accepted")
      } catch { XCTAssertEqual(error as? OIDCDiscoveryError, .invalidMetadata) }
    }
  }

  private func fixture(webFinger: [String: Any], provider: [String: Any]) throws
    -> DiscoveryFixtureTransport
  {
    DiscoveryFixtureTransport([try response(webFinger), try response(provider)])
  }

  private func assertRegistrationRefused(_ discovery: OIDCDiscovery) async {
    do {
      _ = try await discovery.discover(server: server)
      XCTFail("Unsafe registration was accepted")
    } catch {
      XCTAssertEqual(
        error as? OIDCDiscoveryError, .clientIDRequired(dynamicRegistrationAvailable: true))
    }
  }

  private func dynamicDocuments(extra: [String: Any] = [:]) throws -> [HTTPResponse] {
    try [response(webFinger(properties: [:])), response(dynamicProvider(extra: extra))]
  }

  private func dynamicProvider(extra: [String: Any] = [:]) -> [String: Any] {
    let fields: [String: Any] = [
      "registration_endpoint": registrationURL.absoluteString,
      "grant_types_supported": ["authorization_code", "refresh_token"],
    ]
    return provider(extra: fields.merging(extra) { _, new in new })
  }

  private func registrationResponse(
    extra: [String: Any] = [:], at url: URL? = nil, status: Int = 201
  ) throws -> HTTPResponse {
    let fields: [String: Any] = [
      "client_id": "registered-ios-client", "application_type": "native",
      "redirect_uris": ["app.raiun.ios:/oauth"], "response_types": ["code"],
      "grant_types": ["authorization_code", "refresh_token"], "token_endpoint_auth_method": "none",
      "registration_access_token": "unused-synthetic-management-token",
    ]
    return HTTPResponse(
      status: status,
      body: try JSONSerialization.data(withJSONObject: fields.merging(extra) { _, new in new }),
      url: url ?? registrationURL)
  }
  private func response(_ object: [String: Any]) throws -> HTTPResponse {
    HTTPResponse(
      status: 200, body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
  }
  private func webFinger(properties: [String: Any]? = nil) -> [String: Any] {
    [
      "links": [["rel": "http://openid.net/specs/connect/1.0/issuer", "href": issuer]],
      "properties": properties ?? clientProperties(),
    ]
  }
  private func clientProperties() -> [String: Any] {
    ["http://opencloud.eu/ns/oidc/client_id": "ios-client"]
  }
  private func provider(extra: [String: Any] = [:]) -> [String: Any] {
    var object: [String: Any] = [
      "issuer": issuer, "authorization_endpoint": "https://identity.example.test/authorize",
      "token_endpoint": "https://identity.example.test/token",
    ]
    object.merge(extra) { _, replacement in replacement }
    return object
  }
}
