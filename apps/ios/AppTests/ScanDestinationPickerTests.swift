import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class ScanDestinationPickerTests: XCTestCase {
  private let space = CloudSpace(
    id: "synthetic-project", name: "Synthetic Project",
    davRoot: URL(string: "https://cloud.example.test/dav/spaces/project")!, rootItemID: "project",
    isProject: true)

  func testCandidateKeepsExactOrdinaryChildIdentityAndParentSpace() throws {
    let root = ScanFolderCandidate(root: space)
    let expected = root.url.appendingPathComponent("Notes")
    let candidate = try XCTUnwrap(
      ScanFolderCandidate(child: folder(at: expected), in: root, expectedURL: expected))
    XCTAssertEqual(root.itemID, space.rootItemID)
    XCTAssertEqual(root.url, space.davRoot)
    XCTAssertEqual(candidate.space, space)
    XCTAssertEqual(candidate.itemID, "notes")
    XCTAssertEqual(candidate.url, expected)
  }

  func testCandidateRejectsEncryptedFilesAliasesAndForeignChildren() {
    let root = ScanFolderCandidate(root: space)
    let expected = root.url.appendingPathComponent("Notes")
    let rejected = [
      folder(at: expected, encrypted: true),
      folder(at: expected, isFolder: false),
      folder(at: expected, id: root.itemID),
      folder(at: expected, id: ""),
      folder(at: root.url.appendingPathComponent("Other/Notes")),
      folder(at: URL(string: "https://outside.example.test/dav/spaces/project/Notes")!),
      folder(at: URL(string: expected.absoluteString + "?injected=true")!),
      folder(at: URL(string: root.url.absoluteString + "/%4Eotes")!),
    ]
    for row in rejected {
      XCTAssertNil(ScanFolderCandidate(child: row, in: root, expectedURL: expected))
    }
  }

  private func folder(
    at url: URL, id: String = "notes", isFolder: Bool = true, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Notes", url: url, isFolder: isFolder, size: nil, modifiedAt: nil,
      etag: nil, isEncryptedBoundary: encrypted)
  }
}

#if DEBUG
  @MainActor
  extension ScanDestinationPickerTests {
    func testSettingsScopeNeedsNoBrowserFolderAndPreservesBrowserSelection() throws {
      let (store, scene, _) = try fixture()
      XCTAssertNil(store.folderDestination())
      let scope = try store.cameraBackupDestinationScope(scene: scene)
      XCTAssertNil(scope.origin)
      XCTAssertTrue(store.scanDestinationScopeIsCurrent(scope))
      XCTAssertTrue(try store.scanDestinationRoots(scope).isEmpty)
      XCTAssertNil(store.selectedSpace)
      XCTAssertNil(store.folder)
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    func testAccountChangeAndOwnerSceneDeparturePermanentlyInvalidateOldScope() throws {
      let (store, scene, account) = try fixture()
      let scope = try store.cameraBackupDestinationScope(scene: scene)
      _ = store.appLock.registerScene(state: .active, at: 1)
      store.appLock.sceneChanged(scene, to: .inactive, at: 2)
      XCTAssertFalse(store.scanDestinationScopeIsCurrent(scope))
      XCTAssertThrowsError(try store.scanDestinationRoots(scope))
      store.appLock.sceneChanged(scene, to: .active, at: 3)
      XCTAssertFalse(store.scanDestinationScopeIsCurrent(scope))
      let fresh = try store.cameraBackupDestinationScope(scene: scene)
      let other = SavedAccount(
        id: "other", server: account.server, username: "other", displayName: "Other")
      store.adoptUITest(account: other, space: nil, items: [], sampleMode: false)
      XCTAssertFalse(store.scanDestinationScopeIsCurrent(fresh))
      store.adoptUITest(account: account, space: nil, items: [], sampleMode: false)
      XCTAssertFalse(store.scanDestinationScopeIsCurrent(fresh))
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    func testFolderBackupSettingsScopeBindsTheProfilesSessionAndOwnerScene() throws {
      let (store, scene, account) = try fixture()
      let session = try XCTUnwrap(store.searchContext())
      let scope = try store.folderBackupDestinationScope(session: session, scene: scene)
      XCTAssertNil(scope.origin)
      XCTAssertEqual(scope.session.id, session.id)
      XCTAssertTrue(store.folderBackupDestinationScopeIsCurrent(scope))
      XCTAssertTrue(try store.scanDestinationRoots(scope).isEmpty)
      let cameraScope = try store.cameraBackupDestinationScope(scene: scene)
      XCTAssertFalse(store.folderBackupDestinationScopeIsCurrent(cameraScope))

      let otherScene = store.appLock.registerScene(state: .active, at: 1)
      XCTAssertTrue(store.folderBackupDestinationScopeIsCurrent(scope))
      store.appLock.sceneChanged(scene, to: .inactive, at: 2)
      XCTAssertThrowsError(
        try store.folderBackupDestinationScope(session: session, scene: scene))
      XCTAssertFalse(store.folderBackupDestinationScopeIsCurrent(scope))
      XCTAssertNoThrow(try store.folderBackupDestinationScope(session: session, scene: otherScene))
      store.appLock.sceneChanged(scene, to: .active, at: 3)
      XCTAssertFalse(store.folderBackupDestinationScopeIsCurrent(scope))

      store.adoptUITest(account: account, space: nil, items: [], sampleMode: false)
      let refreshed = try XCTUnwrap(store.searchContext())
      XCTAssertNotEqual(refreshed.generation, session.generation)
      XCTAssertThrowsError(try store.folderBackupDestinationScope(session: session, scene: scene))
      XCTAssertNoThrow(try store.folderBackupDestinationScope(session: refreshed, scene: scene))
      XCTAssertNil(store.folder)
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    func testFolderBackupSettingsPickerRefusesAdmissionDuringAnActiveBackup() async throws {
      let (store, scene, _) = try fixture()
      let session = try XCTUnwrap(store.searchContext())
      let scope = try store.folderBackupDestinationScope(session: session, scene: scene)
      let run = try store.folderBackupRuns.start { FolderBackupSummary() }

      XCTAssertFalse(store.folderBackupDestinationScopeIsCurrent(scope))
      XCTAssertThrowsError(try store.scanDestinationRoots(scope))
      XCTAssertThrowsError(try store.folderBackupDestinationScope(session: session, scene: scene)) {
        guard case FolderBackupRunError.busy = $0 else {
          return XCTFail("Expected the active backup to block a second setup")
        }
      }

      _ = try await run.value
      XCTAssertNoThrow(try store.folderBackupDestinationScope(session: session, scene: scene))
    }

    private func fixture() throws -> (AppStore, AppLockSceneState.ID, SavedAccount) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let account = SavedAccount(
        id: "camera-synthetic", server: URL(string: "https://cloud.example.invalid")!,
        username: "synthetic", displayName: "Synthetic")
      let store = AppStore(testLibrary: FileLibrary(storageRoot: root))
      store.adoptUITest(account: account, space: nil, items: [], sampleMode: false)
      let scene = store.appLock.registerScene(state: .active, at: 0)
      return (store, scene, account)
    }
  }
#endif
