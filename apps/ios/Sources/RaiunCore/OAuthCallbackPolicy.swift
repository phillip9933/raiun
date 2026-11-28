import Foundation

public enum OAuthCallbackError: Error, Equatable, Sendable, LocalizedError {
    case invalidRedirect, invalidParameters, stateMismatch, issuerMismatch, authorizationRejected, endpointCollision

    public var errorDescription: String? {
        switch self {
        case .invalidRedirect, .invalidParameters: "The sign-in return was invalid. Start sign-in again."
        case .stateMismatch: "This sign-in return does not match the pending request. Start sign-in again."
        case .issuerMismatch: "The sign-in return did not identify the expected identity provider."
        case .authorizationRejected: "The identity provider did not authorize sign-in."
        case .endpointCollision: "The identity provider's sign-in address contains conflicting settings."
        }
    }
}

/// Short-lived callback fields. Do not persist or log these values.
public struct OAuthCodeCallback: Sendable {
    public let code: String
    public let state: String
    public let issuer: String?
}

/// Additional checks around AppAuth's own state and PKCE validation. This policy
/// must run on the raw browser return before AppAuth can exchange a code.
public struct OAuthCallbackPolicy: Sendable {
    private let issuer: String
    private let requiresIssuer: Bool
    private static let maximumCallbackBytes = 64 * 1_024

    public init(issuer: String, requiresIssuer: Bool) {
        self.issuer = issuer
        self.requiresIssuer = requiresIssuer
    }

    public static func matchesRedirect(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme == "app.raiun.ios" && parts.host == nil && parts.port == nil &&
            parts.user == nil && parts.password == nil && parts.percentEncodedPath == "/oauth" && parts.fragment == nil
    }

    public func validate(_ url: URL, expectedState: String) throws -> OAuthCodeCallback {
        guard Self.matchesRedirect(url), url.absoluteString.utf8.count <= Self.maximumCallbackBytes else {
            throw OAuthCallbackError.invalidRedirect
        }
        let parameters = try Self.parameters(url)
        guard let state = parameters["state"], !expectedState.isEmpty, state == expectedState else {
            throw OAuthCallbackError.stateMismatch
        }
        let returnedIssuer = parameters["iss"]
        if let returnedIssuer {
            // Swift String equality normalizes Unicode; issuer identifiers require
            // their exact spelling, including the original Unicode representation.
            guard returnedIssuer.utf8.elementsEqual(issuer.utf8), !returnedIssuer.isEmpty else {
                throw OAuthCallbackError.issuerMismatch
            }
        } else if requiresIssuer { throw OAuthCallbackError.issuerMismatch }
        if parameters["error"] != nil { throw OAuthCallbackError.authorizationRejected }
        guard let code = parameters["code"], !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              parameters["access_token"] == nil, parameters["id_token"] == nil,
              parameters["token_type"] == nil, parameters["expires_in"] == nil else {
            throw OAuthCallbackError.invalidParameters
        }
        return OAuthCodeCallback(code: code, state: state, issuer: returnedIssuer)
    }

    public static func validateAuthorizationEndpoint(_ url: URL) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.fragment == nil else {
            throw CloudError.invalidEndpoint
        }
        let owned: Set<String> = ["response_type", "client_id", "client_secret", "redirect_uri", "scope", "state", "nonce",
                                  "code_challenge", "code_challenge_method", "code_verifier", "response_mode", "request", "request_uri"]
        let values = try parameters(url)
        guard owned.isDisjoint(with: Set(values.keys)) else { throw OAuthCallbackError.endpointCollision }
    }

    private static func parameters(_ url: URL) throws -> [String: String] {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OAuthCallbackError.invalidParameters
        }
        // AppAuth uses form decoding, including '+' as space. Apply the same decoding
        // before comparing names, duplicates, state and exact issuer identifiers.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        var result: [String: String] = [:]
        for item in parts.queryItems ?? [] {
            guard !item.name.isEmpty, let value = item.value,
                  !item.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  result.updateValue(value, forKey: item.name) == nil else {
                throw OAuthCallbackError.invalidParameters
            }
        }
        return result
    }
}
