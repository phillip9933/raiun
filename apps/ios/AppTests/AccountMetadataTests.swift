import Foundation
import XCTest

@testable import Raiun

final class AccountMetadataTests: XCTestCase {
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
