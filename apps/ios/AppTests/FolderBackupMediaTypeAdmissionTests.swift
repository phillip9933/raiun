import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderBackupMediaTypeAdmissionTests: XCTestCase {
  @MainActor
  func testSealedSessionCannotChangeTheBackupType() {
    let store = AppStore()
    let account = SavedAccount(
      id: UUID().uuidString, server: URL(string: "https://backup.example.test")!,
      username: "synthetic", displayName: "Synthetic")
    let session = AccountSearchContext(account: account, generation: store.contextGeneration)
    XCTAssertThrowsError(
      try store.updateFolderBackupMediaType(
        .photos, profileID: UUID(), session: session, expectedRevision: UUID())
    ) {
      XCTAssertEqual($0 as? FolderBackupProfileError, .changed)
    }
  }

  @MainActor
  func testRunningBackupRefusesTypeEditsBeforeAccessingStorage() async throws {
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
      try store.updateFolderBackupMediaType(
        .videos, profileID: UUID(), session: session, expectedRevision: UUID())
    ) {
      guard let error = $0 as? FolderBackupRunError, case .busy = error else {
        return XCTFail("An active backup must prevent filter changes.")
      }
    }
    task.cancel()
    await store.folderBackupRuns.drain()
  }
}
