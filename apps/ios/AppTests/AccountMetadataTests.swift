import Foundation
import XCTest

@testable import Raiun

final class AccountMetadataTests: XCTestCase {
  func testDecodedOAuthMetadataRequiresMatchingOuterAccountAndServer() throws {
    let binding = OAuthSessionBinding(
      accountID: "saved-account", server: URL(string: "https://cloud.example.test")!,
      issuer: "https://id.example.test", clientID: "ios-client",
      authorizationEndpoint: URL(string: "https://id.example.test/authorize")!,
      tokenEndpoint: URL(string: "https://id.example.test/token")!)
    let original = SavedAccount(
      id: binding.accountID, server: binding.server, username: "",
      displayName: "Test account", oauth: binding)
    let bytes = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(SavedAccount.self, from: bytes)
    XCTAssertEqual(try decoded.requiredOAuthBinding(), binding)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    for (field, replacement) in [("id", "other-account"), ("server", "https://other.example.test")]
    {
      let saved = object[field]
      object[field] = replacement
      let changed = try JSONDecoder().decode(
        SavedAccount.self,
        from: JSONSerialization.data(withJSONObject: object))
      XCTAssertThrowsError(try changed.requiredOAuthBinding())
      object[field] = saved
    }
  }

  func testExistingAppPasswordMetadataDecodesWithoutOAuthMigrationOrCredentialChanges() throws {
    // This is the accounts payload written before browser sign-in was added.
    let original = Data(
      """
      [{"id":"existing-account","server":"https://cloud.example.test",
        "username":"alex","displayName":"Alex"}]
      """.utf8)
    let accounts = try JSONDecoder().decode([SavedAccount].self, from: original)
    let account = try XCTUnwrap(accounts.first)
    XCTAssertNil(account.oauth)
    XCTAssertEqual(account.id, "existing-account")
    XCTAssertEqual(account.username, "alex")
    XCTAssertEqual(account.server.absoluteString, "https://cloud.example.test")
    let saved = try JSONEncoder().encode(accounts)
    XCTAssertEqual(try JSONDecoder().decode([SavedAccount].self, from: saved), accounts)
  }
}
