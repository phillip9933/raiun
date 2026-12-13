import Foundation
import XCTest

@testable import Raiun

final class BackupHubContextTests: XCTestCase {
  private func account(_ id: String) -> SavedAccount {
    SavedAccount(
      id: id, server: URL(string: "https://example.invalid")!,
      username: "synthetic", displayName: "Fixture")
  }

  func testLoadingThenReadyAndTemporaryInterruptionKeepOneSession() throws {
    XCTAssertNil(BackupHubContext.unavailable.session(retaining: nil))
    let ready = BackupHubContext.ready(account("first"), UUID())
    let session = try XCTUnwrap(ready.session(retaining: nil))
    let paused = BackupHubContext.interrupted.session(retaining: session)
    XCTAssertEqual(ready.session(retaining: paused)?.id, session.id)
    XCTAssertNil(BackupHubContext.unavailable.session(retaining: paused))
    XCTAssertNotEqual(ready.session(retaining: nil)?.id, session.id)
  }

  func testAccountSwitchAndReauthenticationReplaceProfileState() throws {
    let generation = UUID()
    let accountA = account("first")
    let old = try XCTUnwrap(BackupHubContext.ready(accountA, generation).session(retaining: nil))
    let switched = BackupHubContext.ready(account("second"), generation).session(retaining: old)
    XCTAssertEqual(switched?.account.id, "second")
    XCTAssertNotEqual(switched?.id, old.id)
    let refreshed = BackupHubContext.ready(accountA, UUID()).session(retaining: old)
    XCTAssertNotEqual(refreshed?.generation, generation)
    XCTAssertNotEqual(refreshed?.id, old.id)
  }
}
