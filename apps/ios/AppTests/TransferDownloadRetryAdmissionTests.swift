#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class TransferDownloadRetryAdmissionTests: XCTestCase {
    func testCaptureRequiresAnExactRetainedRowAndDoesNotEnqueueAnything() throws {
      let (store, entry, scene) = try fixture()
      let scope = try store.captureTransferDownloadRetry(entry, scene: scene)
      XCTAssertTrue(store.transferDownloadRetryIsCurrent(scope))
      XCTAssertEqual(store.library.transfers.count, 1)
      var changed = entry
      changed.received += 1
      XCTAssertThrowsError(try store.captureTransferDownloadRetry(changed, scene: scene))
      store.library.forgetRemovedAccount(entry.accountID)
      XCTAssertFalse(store.transferDownloadRetryIsCurrent(scope))
    }

    func testOwnerSceneRevisionAndLockCannotBeBorrowedFromAnotherWindow() throws {
      let (store, entry, scene) = try fixture()
      let scope = try store.captureTransferDownloadRetry(entry, scene: scene)
      _ = store.appLock.registerScene(state: .active, at: 1)
      store.appLock.sceneChanged(scene, to: .inactive, at: 1)
      XCTAssertFalse(store.transferDownloadRetryIsCurrent(scope))
      store.appLock.sceneChanged(scene, to: .active, at: 2)
      XCTAssertFalse(store.transferDownloadRetryIsCurrent(scope))
      let fresh = try store.captureTransferDownloadRetry(entry, scene: scene)
      store.appLock.lock()
      XCTAssertFalse(store.transferDownloadRetryIsCurrent(fresh))
    }

    func testAccountContextDepartureInvalidatesTheOldRetry() throws {
      let (store, entry, scene) = try fixture()
      let scope = try store.captureTransferDownloadRetry(entry, scene: scene)
      let other = SavedAccount(
        id: UUID().uuidString, server: scope.account.server, username: "other", displayName: "Other"
      )
      store.adoptUITest(account: other, space: entry.space, items: [], sampleMode: false)
      XCTAssertFalse(store.transferDownloadRetryIsCurrent(scope))
    }

    func testDriverRefusesASubstitutedItemBeforeCredentialOrNetworkWork() async throws {
      let (store, entry, scene) = try fixture()
      let scope = try store.captureTransferDownloadRetry(entry, scene: scene)
      let driver = store.transferDownloadRetryDriver(scope)
      let other = CloudItem(
        id: "different", name: entry.item.name, url: entry.item.url, isFolder: false,
        size: entry.item.size, modifiedAt: nil, etag: entry.item.etag)
      do {
        _ = try await driver.enqueue(other)
        XCTFail("A retry cannot look up or adopt another file.")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertEqual(store.library.transfers.count, 1)
    }

    private func fixture() throws -> (AppStore, TransferEntry, AppLockSceneState.ID) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let account = SavedAccount(
        id: UUID().uuidString, server: URL(string: "https://cloud.example.invalid")!,
        username: "synthetic", displayName: "Synthetic")
      let space = CloudSpace(
        id: "space", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/space/"), rootItemID: "root")
      let item = CloudItem(
        id: "file", name: "file.txt", url: space.davRoot.appendingPathComponent("file.txt"),
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
      let entry = TransferEntry(
        id: UUID().uuidString, accountID: account.id, item: item, space: space, startedAt: Date(),
        status: .failed, received: 2)
      try JSONEncoder().encode([entry]).write(to: root.appendingPathComponent("transfers.json"))
      let library = FileLibrary(storageRoot: root)
      let store = AppStore(testLibrary: library)
      store.adoptUITest(account: account, space: space, items: [], sampleMode: false)
      try library.restore(accounts: [account])
      library.admit(account.id)
      library.selectAccount(account.id)
      let scene = store.appLock.registerScene(state: .active, at: 0)
      return (store, entry, scene)
    }
  }
#endif
