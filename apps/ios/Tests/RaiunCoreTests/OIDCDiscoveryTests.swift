import Foundation
import XCTest

@testable import RaiunCore

private actor DiscoveryFixtureTransport: HTTPTransport {
  var responses: [HTTPResponse]
  var requests: [URLRequest] = []
  var limits: [Int] = []
  init(_ responses: [HTTPResponse]) { self.responses = responses }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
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
      webFinger: metadata, provider: provider(extra: ["scopes_supported": false]))
    let config = try await OIDCDiscovery(transport: transport).discover(
      server: server, administratorClientID: "admin-client")
    XCTAssertEqual(config.clientID, "advertised-client")
    XCTAssertEqual(config.scopes, ["openid", "profile", "opencloud", "token,with-comma"])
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

  func testMissingClientIDReportsDynamicDescriptorWithoutRegistering() async throws {
    for dynamic in [false, true] {
      var fields: [String: Any] = [:]
      if dynamic { fields["registration_endpoint"] = "https://identity.example.test/register" }
      let transport = try fixture(
        webFinger: webFinger(properties: [:]), provider: provider(extra: fields))
      do {
        _ = try await OIDCDiscovery(transport: transport).discover(server: server)
        XCTFail("Missing iOS client ID accepted")
      } catch {
        XCTAssertEqual(
          error as? OIDCDiscoveryError, .clientIDRequired(dynamicRegistrationAvailable: dynamic))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
      XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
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
