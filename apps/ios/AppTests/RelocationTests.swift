#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class RelocationTests: XCTestCase {
    func testFactoryCapturesSourceAndIndependentDestinationValidationPreservesFilesState() throws {
      let store = fixture()
      let originalItems = store.items
      let originalSpace = try XCTUnwrap(store.selectedSpace)
      let originalFolder = try XCTUnwrap(store.folder)
      let item = try XCTUnwrap(store.items.first)
      let target = try XCTUnwrap(store.relocationTarget(item: item, operation: .copy))
      XCTAssertEqual(
        originalSpace.davRoot.absoluteString, "https://cloud.example.invalid/dav/spaces/personal/")

      let destination = try store.relocationDestination(
        for: target, space: originalSpace, folder: originalFolder, name: "New name.txt")

      XCTAssertEqual(target.account, store.selectedAccount)
      XCTAssertEqual(target.space, originalSpace)
      XCTAssertEqual(target.folder, originalFolder)
      XCTAssertEqual(target.item, item)
      XCTAssertEqual(target.operation.title, "Copy")
      XCTAssertEqual(destination.lastPathComponent, "New name.txt")
      XCTAssertEqual(store.items, originalItems)
      XCTAssertEqual(store.selectedSpace, originalSpace)
      XCTAssertEqual(store.folder, originalFolder)
    }

    func testFactoryRefusesEncryptedAndUnlistedSources() throws {
      let store = fixture(encrypted: true)
      let encrypted = try XCTUnwrap(store.items.first)
      XCTAssertNil(store.relocationTarget(item: encrypted, operation: .move))
      let ordinaryStore = fixture()
      let unlisted = CloudItem(
        id: "unlisted", name: "Unlisted.txt", url: encrypted.url,
        isFolder: false, size: 6, modifiedAt: nil, etag: "\"observed\"")
      XCTAssertNil(ordinaryStore.relocationTarget(item: unlisted, operation: .copy))
    }

    func testAccountChangeInvalidatesTargetBeforeDestinationBrowseOrMutation() async throws {
      let store = fixture()
      let item = try XCTUnwrap(store.items.first)
      let target = try XCTUnwrap(store.relocationTarget(item: item, operation: .move))
      let different = SavedAccount(
        id: "different-account", server: URL(string: "https://different.example.invalid")!,
        username: "test", displayName: "Other account")
      store.adoptUITest(account: different, space: target.space, items: [item])

      XCTAssertFalse(store.relocationContextIsCurrent(target))
      XCTAssertThrowsError(try store.relocationSpaces(for: target))
      do {
        _ = try await store.relocationFolders(
          for: target, space: target.space, folder: target.space.davRoot)
        XCTFail("A stale target must not browse a destination.")
      } catch { XCTAssertTrue(error is RelocationError) }
      do {
        try await store.relocate(
          target, to: target.space, folder: target.space.davRoot, name: "Other.txt")
        XCTFail("A stale target must not acquire credentials or mutate.")
      } catch { XCTAssertTrue(error is RelocationError) }
    }

    func testLeavingSourceFolderInvalidatesCapturedGeneration() async throws {
      let store = fixture()
      let item = try XCTUnwrap(store.items.first)
      let target = try XCTUnwrap(store.relocationTarget(item: item, operation: .copy))

      // At the Space root this is a local navigation step; it performs no request.
      await store.goBack()

      XCTAssertFalse(store.relocationContextIsCurrent(target))
      XCTAssertThrowsError(try store.relocationSpaces(for: target))
    }

    func testLateRelocationMessageCannotReplaceAnotherAccountsMessage() throws {
      let store = fixture()
      let item = try XCTUnwrap(store.items.first)
      let target = try XCTUnwrap(store.relocationTarget(item: item, operation: .move))
      store.reportRelocationMessage("Current operation message", for: target)
      XCTAssertEqual(store.message, "Current operation message")
      let other = SavedAccount(
        id: "other-account", server: URL(string: "https://other.example.invalid")!,
        username: "other", displayName: "Other account")
      store.adoptUITest(account: other, space: target.space, items: [item])
      store.message = "Current account message"

      store.reportRelocationMessage("Late cancellation", for: target)
      store.reportRelocationMessage("Late refresh failure", for: target)

      XCTAssertEqual(store.message, "Current account message")
    }

    func testDestinationRefusesUnlistedSpaceOutsideRootAndUnchangedOrDescendantPaths() throws {
      let store = fixture(folder: true)
      let item = try XCTUnwrap(store.items.first)
      let target = try XCTUnwrap(store.relocationTarget(item: item, operation: .move))
      let root = target.space.davRoot
      let foreign = CloudSpace(
        id: "foreign", name: "Foreign", davRoot: root, rootItemID: "other-root")
      XCTAssertThrowsError(
        try store.relocationDestination(
          for: target, space: foreign, folder: root, name: "Other"))
      XCTAssertThrowsError(
        try store.relocationDestination(
          for: target, space: target.space,
          folder: URL(string: "https://other.example.invalid/folder")!, name: "Other"))
      XCTAssertThrowsError(
        try store.relocationDestination(
          for: target, space: target.space, folder: root, name: item.name))
      XCTAssertThrowsError(
        try store.relocationDestination(
          for: target, space: target.space, folder: item.url, name: "Descendant"))
      XCTAssertThrowsError(
        try store.relocationDestination(
          for: target, space: target.space, folder: root, name: "../escape"))
      XCTAssertThrowsError(
        try store.relocationDestination(
          for: target, space: target.space, folder: root, name: "Secret.vault"))
    }

    func testCancelledBrowseStopsBeforeCredentialAccess() async throws {
      let store = fixture()
      let item = try XCTUnwrap(store.items.first)
      let target = try XCTUnwrap(store.relocationTarget(item: item, operation: .copy))
      // The main actor keeps this task queued until cancellation is installed.
      let operation = Task {
        try await store.relocationFolders(
          for: target, space: target.space, folder: target.space.davRoot)
      }
      operation.cancel()

      do {
        _ = try await operation.value
        XCTFail("A cancelled browse must stop before looking for a saved credential.")
      } catch { XCTAssertTrue(error is CancellationError) }
    }

    private func fixture(encrypted: Bool = false, folder: Bool = false) -> AppStore {
      let server = URL(string: "https://cloud.example.invalid")!
      let root = server.appendingPathComponent("dav/spaces/personal", isDirectory: true)
      let account = SavedAccount(
        id: "fixture-account", server: server, username: "test", displayName: "Test")
      let space = CloudSpace(id: "personal", name: "Personal", davRoot: root, rootItemID: "root")
      let item = CloudItem(
        id: "source", name: folder ? "Source" : "Source.txt",
        url: root.appendingPathComponent(folder ? "Source" : "Source.txt", isDirectory: folder),
        isFolder: folder,
        size: folder ? nil : 6, modifiedAt: nil, etag: "\"observed\"",
        isEncryptedBoundary: encrypted)
      let store = AppStore()
      store.adoptUITest(account: account, space: space, items: [item])
      return store
    }
  }
#endif
