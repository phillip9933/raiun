import Foundation
import XCTest

@testable import Raiun

final class BackupHubContextTests: XCTestCase {
  private func account(_ id: String, server: String = "https://example.invalid") -> SavedAccount {
    SavedAccount(
      id: id, server: URL(string: server)!,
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

  @MainActor
  func testHubTabSurvivesFreshSessionAndStaysWithItsSceneAndAccount() throws {
    let sceneTab = BackupHubTabSelection()
    let otherSceneTab = BackupHubTabSelection()
    let savedAccount = account("first")
    let initial = try XCTUnwrap(
      BackupHubContext.ready(savedAccount, UUID()).session(retaining: nil))
    XCTAssertFalse(sceneTab.showsSync(for: initial.account))
    sceneTab.selectSync(true, for: initial.account)

    let cleared = BackupHubContext.unavailable.session(retaining: initial)
    let resumed = try XCTUnwrap(
      BackupHubContext.ready(savedAccount, UUID()).session(retaining: cleared))
    XCTAssertNotEqual(resumed.id, initial.id)
    XCTAssertTrue(sceneTab.showsSync(for: resumed.account))
    XCTAssertFalse(otherSceneTab.showsSync(for: resumed.account))
    XCTAssertFalse(sceneTab.showsSync(for: account("second")))
    XCTAssertFalse(sceneTab.showsSync(for: account("first", server: "https://other.invalid")))

    sceneTab.selectSync(false, for: resumed.account)
    XCTAssertFalse(sceneTab.showsSync(for: resumed.account))
  }
}
