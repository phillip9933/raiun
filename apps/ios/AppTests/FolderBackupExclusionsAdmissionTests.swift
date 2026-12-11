import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderBackupExclusionsAdmissionTests: XCTestCase {
  func testRowDraftReopensExistingPatternsAndPreservesMeaningfulSpaces() throws {
    var draft = FolderBackupExclusionDraft(patterns: "  *.tmp\r\n\r\nCache/\n")
    XCTAssertEqual(draft.exclusions, "  *.tmp\nCache/")
    XCTAssertTrue(draft.isValid)
    let oldID = try XCTUnwrap(draft.rules.first?.id)
    let newID = try XCTUnwrap(draft.add())
    XCTAssertNotEqual(oldID, newID)
    draft.rules[draft.rules.count - 1].pattern = "/absolute"
    XCTAssertFalse(draft.isValid)
    draft.remove(newID)
    XCTAssertTrue(draft.isValid)
    XCTAssertEqual(draft.rules.first?.id, oldID)
    XCTAssertEqual(draft.exclusions, "  *.tmp\nCache/")
  }

  func testRowDraftKeepsAnEditableBlankAndCapsItsRuleCount() throws {
    var draft = FolderBackupExclusionDraft()
    let first = try XCTUnwrap(draft.rules.first?.id)
    draft.rules[0].pattern = "Cache/"
    draft.remove(first)
    XCTAssertEqual(draft.rules.map(\.id), [first])
    XCTAssertTrue(draft.isValid)
    XCTAssertEqual(draft.exclusions, "")
    for _ in 1..<100 { XCTAssertNotNil(draft.add()) }
    XCTAssertFalse(draft.canAdd)
    XCTAssertNil(draft.add())
    XCTAssertEqual(draft.rules.count, 100)
  }

  @MainActor
  func testSealedSessionCannotEditSavedExclusions() {
    let store = AppStore()
    let account = SavedAccount(
      id: UUID().uuidString, server: URL(string: "https://backup.example.test")!,
      username: "synthetic", displayName: "Synthetic")
    let session = AccountSearchContext(account: account, generation: store.contextGeneration)
    XCTAssertThrowsError(
      try store.updateFolderBackupExclusions(
        "*.tmp", profileID: UUID(), session: session, expectedRevision: UUID())
    ) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .changed)
    }
  }

  @MainActor
  func testRunningBackupRefusesExclusionsEditBeforeStorageAccess() async throws {
    let store = AppStore()
    let account = SavedAccount(
      id: UUID().uuidString, server: URL(string: "https://backup.example.test")!,
      username: "synthetic", displayName: "Synthetic")
    let session = AccountSearchContext(account: account, generation: store.contextGeneration)
    let task = try store.folderBackupRuns.start {
      try await Task.sleep(for: .seconds(60))
      return FolderBackupSummary()
    }
    XCTAssertThrowsError(
      try store.updateFolderBackupExclusions(
        "*.tmp", profileID: UUID(), session: session, expectedRevision: UUID())
    ) {
      guard let error = $0 as? FolderBackupRunError, case .busy = error else {
        return XCTFail("An active backup must prevent settings changes.")
      }
    }
    task.cancel()
    await store.folderBackupRuns.drain()
  }
}
