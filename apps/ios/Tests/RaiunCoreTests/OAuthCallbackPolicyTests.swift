import Foundation
import XCTest
@testable import RaiunCore

final class OAuthCallbackPolicyTests: XCTestCase {
    private let issuer = "https://identity.example.test/tenant"

    func testExactCodeReturnRequiresStateAndAdvertisedIssuer() throws {
        let policy = OAuthCallbackPolicy(issuer: issuer, requiresIssuer: true)
        let callback = try policy.validate(returnURL(["code": "synthetic-code", "state": "pending-state", "iss": issuer]),
                                            expectedState: "pending-state")
        XCTAssertEqual(callback.code, "synthetic-code")
        XCTAssertEqual(callback.state, "pending-state")
        XCTAssertEqual(callback.issuer, issuer)
    }

    func testLegacyIssuerOmissionAllowedButSuppliedIssuerMustAlwaysMatch() throws {
        let legacy = OAuthCallbackPolicy(issuer: issuer, requiresIssuer: false)
        XCTAssertNil(try legacy.validate(returnURL(["code": "code", "state": "state"]), expectedState: "state").issuer)
        let mandatory = OAuthCallbackPolicy(issuer: issuer, requiresIssuer: true)
        XCTAssertThrowsError(try mandatory.validate(returnURL(["code": "code", "state": "state"]), expectedState: "state"))
        for value in ["", issuer + "/", "https://IDENTITY.example.test/tenant", "https://other.example.test"] {
            XCTAssertThrowsError(try legacy.validate(returnURL(["code": "code", "state": "state", "iss": value]), expectedState: "state")) {
                XCTAssertEqual($0 as? OAuthCallbackError, .issuerMismatch)
            }
        }
    }

    func testDuplicateCallbackParametersAreRejectedIncludingEncodedNames() throws {
        let policy = OAuthCallbackPolicy(issuer: issuer, requiresIssuer: false)
        for query in ["code=one&code=two&state=s", "code=one&state=s&%73tate=s", "code=one&state=s&extra=one&extra=two",
                      "code=one&state=s&iss=a&iss=b", "code=one&state=s&flag", "code=one&state=s&=value"] {
            let url = try XCTUnwrap(URL(string: "app.raiun.ios:/oauth?" + query))
            XCTAssertThrowsError(try policy.validate(url, expectedState: "s")) {
                XCTAssertEqual($0 as? OAuthCallbackError, .invalidParameters)
            }
        }
    }

    func testIssuerRejectsCanonicallyEquivalentButDifferentlySpelledUnicode() throws {
        let expectedIssuer = "https://identity.example.test/caf\u{00e9}"
        let differentIssuer = "https://identity.example.test/cafe\u{0301}"
        let policy = OAuthCallbackPolicy(issuer: expectedIssuer, requiresIssuer: true)
        XCTAssertNoThrow(try policy.validate(returnURL(["code": "code", "state": "state", "iss": expectedIssuer]),
                                             expectedState: "state"))
        XCTAssertThrowsError(try policy.validate(returnURL(["code": "code", "state": "state", "iss": differentIssuer]),
                                                 expectedState: "state")) {
            XCTAssertEqual($0 as? OAuthCallbackError, .issuerMismatch)
        }
    }

    func testWrongAuthorityPathFragmentAndEncodedPathNeverMatchCallback() throws {
        for raw in ["other.app:/oauth?code=c&state=s", "app.raiun.ios://oauth?code=c&state=s",
                    "app.raiun.ios:///oauth?code=c&state=s", "app.raiun.ios:/other?code=c&state=s",
                    "app.raiun.ios:/%6fauth?code=c&state=s", "app.raiun.ios:/oauth?code=c&state=s#fragment",
                    "app.raiun.ios:/one/../oauth?code=c&state=s"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(OAuthCallbackPolicy.matchesRedirect(url))
            XCTAssertThrowsError(try OAuthCallbackPolicy(issuer: issuer, requiresIssuer: false).validate(url, expectedState: "s"))
        }
    }

    func testRejectsStateMismatchOAuthErrorsImplicitTokensAndBlankCode() throws {
        let policy = OAuthCallbackPolicy(issuer: issuer, requiresIssuer: false)
        for values in [["code": "code", "state": "other"], ["error": "access_denied", "state": "state"],
                       ["code": "", "state": "state"], ["code": "code", "state": "state", "access_token": "synthetic"],
                       ["code": "code", "state": "state", "id_token": "synthetic"]] {
            XCTAssertThrowsError(try policy.validate(returnURL(values), expectedState: "state"))
        }
    }

    func testFormPlusDecodingMatchesAppAuthWithoutChangingLiteralEncodedPlus() throws {
        let policy = OAuthCallbackPolicy(issuer: issuer, requiresIssuer: false)
        let callback = try policy.validate(URL(string: "app.raiun.ios:/oauth?code=a%2Bb&state=a+b")!, expectedState: "a b")
        XCTAssertEqual(callback.code, "a+b")
        XCTAssertEqual(callback.state, "a b")
    }

    func testAuthorizationEndpointRejectsOwnedQueryCollisionsAndRetainsProviderOptions() throws {
        for name in ["client_id", "redirect_uri", "response_type", "state", "nonce", "scope", "code_challenge", "request_uri", "response_mode"] {
            var parts = URLComponents(string: "https://identity.example.test/authorize")!
            parts.queryItems = [URLQueryItem(name: name, value: "conflicting")]
            XCTAssertThrowsError(try OAuthCallbackPolicy.validateAuthorizationEndpoint(try XCTUnwrap(parts.url))) {
                XCTAssertEqual($0 as? OAuthCallbackError, .endpointCollision)
            }
        }
        XCTAssertNoThrow(try OAuthCallbackPolicy.validateAuthorizationEndpoint(URL(string: "https://identity.example.test/authorize?prompt=select_account&tenant=example")!))
        XCTAssertThrowsError(try OAuthCallbackPolicy.validateAuthorizationEndpoint(URL(string: "https://identity.example.test/authorize?%73tate=conflicting")!))
        XCTAssertThrowsError(try OAuthCallbackPolicy.validateAuthorizationEndpoint(URL(string: "http://identity.example.test/authorize")!))
    }

    private func returnURL(_ values: [String: String]) -> URL {
        var parts = URLComponents(string: "app.raiun.ios:/oauth")!
        parts.queryItems = values.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        return parts.url!
    }
}
