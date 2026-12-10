#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class ExistingNoteCopyDestinationTests: XCTestCase {
    func testDestinationRequiresItsOriginalEditorAndOwnerScene() throws {
      let store = AppStore()
      let account = UITestFiles.account
      let space = UITestFiles.space
      let bytes = Data(#"{"type":"doc","content":[]}"#.utf8)
      let item = CloudItem(
        id: "note-source", name: "Original.ocnote",
        url: space.davRoot.appendingPathComponent("Original.ocnote"),
        isFolder: false, size: Int64(bytes.count), modifiedAt: nil, etag: "\"v1\"")
      store.adoptUITest(account: account, space: space, items: [item], sampleMode: false)
      let time = ProcessInfo.processInfo.systemUptime
      let owner = store.appLock.registerScene(state: .active, at: time)
      let other = store.appLock.registerScene(state: .active, at: time)
      let revision = try XCTUnwrap(store.appLock.ownerSceneRevision(owner))
      let selection = try store.captureCloudOCNote(item, ownerScene: owner)
      let source = try VersionedCloudNote(item: item, bytes: bytes, verifiedETag: "\"v1\"")
      let scope = try CloudNoteDraftScope(
        account: CloudAccount(
          id: account.id, server: account.server, displayName: account.displayName),
        space: space, item: item)
      let original = ExistingCloudNoteSession(
        selection: selection, sceneRevision: revision, source: source, scope: scope,
        initialDraft: nil)
      let second = ExistingCloudNoteSession(
        selection: selection, sceneRevision: revision, source: source, scope: scope,
        initialDraft: nil)

      let destination = try XCTUnwrap(store.noteCopyRoot(original))
      XCTAssertEqual(destination.folder.folder, space.davRoot)
      XCTAssertEqual(destination.folder.folderItemID, space.rootItemID)
      XCTAssertNoThrow(try store.requireNoteCopyDestination(destination, session: original))
      XCTAssertThrowsError(try store.requireNoteCopyDestination(destination, session: second))

      store.appLock.sceneChanged(owner, to: .inactive, at: time + 1)
      XCTAssertTrue(store.appLock.sceneIsActive(other))
      XCTAssertNil(store.noteCopyRoot(original))
      XCTAssertThrowsError(try store.requireNoteCopyDestination(destination, session: original))
    }
  }
#endif
