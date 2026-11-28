import Foundation

public enum OIDCClientIDSource: String, Codable, Hashable, Sendable { case advertised, administrator }

public struct OIDCConfiguration: Hashable, Sendable {
    public static let redirectURI = URL(string: "app.raiun.ios:/oauth")!
    public let server: URL
    /// Preserve the identifier spelling: URL equivalence is not issuer equality.
    public let issuer: String
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let registrationEndpoint: URL?
    public let clientID: String
    public let clientIDSource: OIDCClientIDSource
    public let scopes: [String]
    public let authorizationResponseIssParameterSupported: Bool
}

public enum OIDCDiscoveryError: Error, Equatable, Sendable, LocalizedError {
    case invalidMetadata, issuerMismatch, ambiguousIssuer, unsupportedFlow
    case clientIDRequired(dynamicRegistrationAvailable: Bool)

    public var errorDescription: String? {
        switch self {
        case .invalidMetadata: "The server returned invalid sign-in settings. Contact your administrator."
        case .issuerMismatch: "The identity provider does not match the server's sign-in settings."
        case .ambiguousIssuer: "The server returned conflicting identity provider settings."
        case .unsupportedFlow: "This identity provider does not support the required secure sign-in flow."
        case .clientIDRequired(true):
            "This server offers dynamic client registration, which Raiun iOS does not yet use. Enter an administrator-provided iOS client ID."
        case .clientIDRequired(false):
            "Enter an administrator-provided iOS client ID registered for app.raiun.ios:/oauth."
        }
    }
}

/// Unauthenticated metadata discovery only. Browser authorization and token operations
/// belong to an established OAuth library. This type performs no client registration.
public struct OIDCDiscovery: Sendable {
    private let transport: any HTTPTransport
    private static let maximumMetadataBytes = 256 * 1_024
    private static let standardIssuerRelation = "http://openid.net/specs/connect/1.0/issuer"
    private static let legacyIssuerRelation = "http://opencloud.eu/ns/oidc/issuer"

    public init(transport: any HTTPTransport = URLSessionTransport()) { self.transport = transport }

    public func discover(server: URL, administratorClientID: String? = nil) async throws -> OIDCConfiguration {
        try EndpointPolicy.validate(server)
        guard var components = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            throw CloudError.invalidEndpoint
        }
        while components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
        guard let canonicalServer = components.url else { throw CloudError.invalidEndpoint }
        let webFinger = try await webFinger(server: canonicalServer)
        let issuer = webFinger?.issuer ?? canonicalServer.absoluteString
        let issuerURL = try Self.endpoint(issuer, allowQuery: false)
        let endpoint = issuerURL.appendingPathComponent(".well-known/openid-configuration").standardized
        let metadata = try await document(endpoint, as: ProviderMetadata.self)
        guard try Self.metadataString(metadata.issuer) == issuer else { throw OIDCDiscoveryError.issuerMismatch }
        _ = try Self.endpoint(metadata.issuer, allowQuery: false)
        try metadata.validateFlow()
        // Android permits HTTPS endpoints on separate origins. Only this server-selected,
        // exact-matching issuer's document may supply them; no cloud credential is sent here.
        let authorization = try Self.endpoint(metadata.authorizationEndpoint)
        let token = try Self.endpoint(metadata.tokenEndpoint)
        let registration = try metadata.registrationEndpoint.map { try Self.endpoint($0) }
        let advertisedClientID = webFinger?.clientID
        let clientID: String
        let source: OIDCClientIDSource
        if let advertisedClientID {
            clientID = advertisedClientID
            source = .advertised
        } else if let administratorClientID, !administratorClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            clientID = try Self.metadataString(administratorClientID)
            source = .administrator
        } else {
            throw OIDCDiscoveryError.clientIDRequired(dynamicRegistrationAvailable: registration != nil)
        }
        let scopes = try webFinger?.scopes ?? metadata.scopes?.validated(grouped: false) ?? []
        try Task.checkCancellation()
        return OIDCConfiguration(server: canonicalServer, issuer: issuer, authorizationEndpoint: authorization,
                                 tokenEndpoint: token, registrationEndpoint: registration, clientID: clientID,
                                 clientIDSource: source, scopes: scopes.isEmpty ? ["openid", "profile"] : scopes,
                                 authorizationResponseIssParameterSupported: metadata.issuerResponseSupported)
    }

    private func webFinger(server: URL) async throws -> WebFingerSelection? {
        guard var components = URLComponents(url: server.appendingPathComponent(".well-known/webfinger"),
                                             resolvingAgainstBaseURL: false) else { throw CloudError.invalidEndpoint }
        components.queryItems = [URLQueryItem(name: "resource", value: server.absoluteString),
                                 URLQueryItem(name: "rel", value: Self.standardIssuerRelation),
                                 URLQueryItem(name: "platform", value: "ios")]
        guard let endpoint = components.url else { throw CloudError.invalidEndpoint }
        let metadata: WebFingerDocument
        do { metadata = try await document(endpoint, as: WebFingerDocument.self) }
        catch CloudError.http(404) { return nil }
        let links = metadata.links ?? []
        for link in links { _ = try Self.metadataString(link.relation) }
        let standard = links.filter { $0.relation == Self.standardIssuerRelation }
        let selected = standard.isEmpty ? links.filter { $0.relation == Self.legacyIssuerRelation } : standard
        // Unlike first-wins parsing, ambiguous selected relations never choose a provider.
        guard selected.count <= 1 else { throw OIDCDiscoveryError.ambiguousIssuer }
        let issuer = try selected.first.map { link in
            guard let href = link.href else { throw OIDCDiscoveryError.invalidMetadata }
            let identifier = try Self.metadataString(href)
            _ = try Self.endpoint(identifier, allowQuery: false)
            return identifier
        }
        return WebFingerSelection(issuer: issuer, clientID: metadata.properties?.clientID,
                                  scopes: try metadata.properties?.scopes?.validated(grouped: true))
    }

    private func document<Value: Decodable & Sendable>(_ endpoint: URL, as type: Value.Type) async throws -> Value {
        try Task.checkCancellation()
        _ = try Self.endpoint(endpoint.absoluteString)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let response: HTTPResponse
        do { response = try await transport.send(request, maximumResponseBytes: Self.maximumMetadataBytes) }
        catch is CancellationError { throw CancellationError() }
        catch let error as CloudError { throw error }
        catch { throw CloudError.network }
        try Task.checkCancellation()
        guard response.status == 200 else { throw CloudError.http(response.status) }
        guard response.body.count <= Self.maximumMetadataBytes else { throw CloudError.responseTooLarge }
        do { return try JSONDecoder().decode(type, from: response.body) }
        catch { throw OIDCDiscoveryError.invalidMetadata }
    }

    private static func endpoint(_ value: String, allowQuery: Bool = true) throws -> URL {
        guard !value.isEmpty, !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil, parts.fragment == nil,
              allowQuery || parts.query == nil, let url = parts.url,
              parts.port == nil || (1...65_535).contains(parts.port ?? 0) else { throw CloudError.invalidEndpoint }
        return url
    }

    fileprivate static func metadataString(_ value: String) throws -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw OIDCDiscoveryError.invalidMetadata
        }
        return value
    }
}

private struct WebFingerSelection: Sendable {
    let issuer: String?
    let clientID: String?
    let scopes: [String]?
}

private struct WebFingerDocument: Decodable, Sendable {
    let links: [WebFingerLink]?
    let properties: WebFingerProperties?
}

private struct WebFingerLink: Decodable, Sendable {
    let relation: String
    let href: String?
    enum CodingKeys: String, CodingKey { case relation = "rel", href }
}

private struct WebFingerProperties: Decodable, Sendable {
    let clientID: String?
    let scopes: ScopeMetadata?
    enum CodingKeys: String, CodingKey {
        case clientID = "http://opencloud.eu/ns/oidc/client_id"
        case scopes = "http://opencloud.eu/ns/oidc/scopes"
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        clientID = values.contains(.clientID) ? try OIDCDiscovery.metadataString(values.decode(String.self, forKey: .clientID)) : nil
        scopes = try values.decodeIfPresent(ScopeMetadata.self, forKey: .scopes)
    }
}

private struct ScopeMetadata: Decodable, Sendable {
    private let values: [String]?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Preserve an invalid unused provider-scopes field without overriding valid
        // WebFinger scopes. Selection decides whether this field must be validated.
        do { values = try container.decode([String].self) }
        catch { values = nil }
    }
    func validated(grouped: Bool) throws -> [String] {
        guard let values else { throw OIDCDiscoveryError.invalidMetadata }
        return try values.flatMap { value in
            let tokens = grouped ? value.split(separator: " ").map(String.init) : [value]
            guard !tokens.isEmpty, tokens.allSatisfy({ token in
                !token.isEmpty && token.unicodeScalars.allSatisfy { scalar in
                    scalar.value == 0x21 || (0x23...0x5b).contains(scalar.value) || (0x5d...0x7e).contains(scalar.value)
                }
            }) else { throw OIDCDiscoveryError.invalidMetadata }
            return tokens
        }
    }
}

private struct ProviderMetadata: Decodable, Sendable {
    let issuer: String
    let authorizationEndpoint: String
    let tokenEndpoint: String
    let registrationEndpoint: String?
    let scopes: ScopeMetadata?
    let issuerResponseSupported: Bool
    private let responseTypes: [String]?
    private let grantTypes: [String]?
    private let challengeMethods: [String]?

    enum CodingKeys: String, CodingKey {
        case issuer, authorizationEndpoint = "authorization_endpoint", tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint", scopes = "scopes_supported"
        case issuerResponseSupported = "authorization_response_iss_parameter_supported"
        case responseTypes = "response_types_supported", grantTypes = "grant_types_supported"
        case challengeMethods = "code_challenge_methods_supported"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        issuer = try values.decode(String.self, forKey: .issuer)
        authorizationEndpoint = try values.decode(String.self, forKey: .authorizationEndpoint)
        tokenEndpoint = try values.decode(String.self, forKey: .tokenEndpoint)
        registrationEndpoint = values.contains(.registrationEndpoint) ? try values.decode(String.self, forKey: .registrationEndpoint) : nil
        scopes = try values.decodeIfPresent(ScopeMetadata.self, forKey: .scopes)
        issuerResponseSupported = values.contains(.issuerResponseSupported) ? try values.decode(Bool.self, forKey: .issuerResponseSupported) : false
        responseTypes = values.contains(.responseTypes) ? try values.decode([String].self, forKey: .responseTypes) : nil
        grantTypes = values.contains(.grantTypes) ? try values.decode([String].self, forKey: .grantTypes) : nil
        challengeMethods = values.contains(.challengeMethods) ? try values.decode([String].self, forKey: .challengeMethods) : nil
    }

    func validateFlow() throws {
        for (advertised, required) in [(responseTypes, "code"), (grantTypes, "authorization_code"), (challengeMethods, "S256")] {
            guard let advertised else { continue }
            for value in advertised { _ = try OIDCDiscovery.metadataString(value) }
            guard advertised.contains(required) else { throw OIDCDiscoveryError.unsupportedFlow }
        }
    }
}
