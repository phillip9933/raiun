#if DEBUG
  import RaiunCore
  import UIKit
  import XCTest

  @testable import Raiun

  @MainActor
  final class OfflineImageThumbnailTests: XCTestCase {
    func testCommittedImageReadsWithoutAnOpenSpaceAndRetiresOnReplacementOrRemoval() async throws {
      let harness = try fixture()
      let (store, account, scene, catalog, record, image) = harness
      XCTAssertNil(store.selectedSpace)
      XCTAssertNil(store.folder)
      XCTAssertNil(store.fileVersionsContext(for: record.item))
      let first = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      let firstBytes = try await first.bytes(in: store)
      XCTAssertEqual(firstBytes, image)
      let thumbnail = try XCTUnwrap(firstBytes.flatMap(FileThumbnailImage.decodeSharedStillImage))
      XCTAssertGreaterThan(thumbnail.width, 0)

      let replacement = OfflineRecord(
        accountID: account.id, item: record.item, spaceID: record.spaceID)
      let staging = try catalog.stagingURL(for: replacement)
      try image.write(to: staging)
      _ = try catalog.commit(replacement, downloadedFile: staging, replacing: record)
      store.library.selectAccount(account.id)

      XCTAssertFalse(first.isCurrent(in: store, records: store.library.offline))
      let oldBytes = try await first.bytes(in: store)
      XCTAssertNil(oldBytes)
      let second = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: replacement, scene: scene, store: store))
      XCTAssertNotEqual(first.key, second.key)
      let replacementBytes = try await second.bytes(in: store)
      XCTAssertEqual(replacementBytes, image)

      store.library.removeOffline(replacement)
      XCTAssertFalse(second.isCurrent(in: store, records: store.library.offline))
      let removedBytes = try await second.bytes(in: store)
      XCTAssertNil(removedBytes)
    }

    func testOwnerDepartureAccountChangeAndLockRevokeThePriorScope() async throws {
      let (store, account, scene, _, record, _) = try fixture()
      let first = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      store.appLock.sceneChanged(scene, to: .inactive, at: 1)
      XCTAssertFalse(first.isCurrent(in: store, records: store.library.offline))
      store.appLock.sceneChanged(scene, to: .active, at: 2)
      XCTAssertFalse(first.isCurrent(in: store, records: store.library.offline))
      let second = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      XCTAssertNotEqual(first.key, second.key)

      let other = SavedAccount(
        id: UUID().uuidString, server: account.server, username: "other", displayName: "Other")
      store.adoptUITest(account: other, space: nil, items: [], sampleMode: false)
      XCTAssertNil(OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      let oldBytes = try await second.bytes(in: store)
      XCTAssertNil(oldBytes)

      store.adoptUITest(account: account, space: nil, items: [], sampleMode: false)
      let third = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      store.appLock.lock()
      XCTAssertNil(OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      let sealedBytes = try await third.bytes(in: store)
      XCTAssertNil(sealedBytes)
    }

    private func fixture() throws -> (
      AppStore, SavedAccount, AppLockSceneState.ID, OfflineCatalog, OfflineRecord, Data
    ) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let account = SavedAccount(
        id: UUID().uuidString, server: URL(string: "https://cloud.example.invalid")!,
        username: "synthetic", displayName: "Synthetic")
      let image = try XCTUnwrap(
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
          context.cgContext.setFillColor(UIColor.blue.cgColor)
          context.cgContext.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }.pngData())
      let item = CloudItem(
        id: "image", name: "photo.png",
        url: account.server.appendingPathComponent("dav/spaces/saved/photo.png"),
        isFolder: false, size: Int64(image.count), modifiedAt: nil, etag: "\"v1\"")
      let record = OfflineRecord(accountID: account.id, item: item, spaceID: "saved")
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline"))
      let staging = try catalog.stagingURL(for: record)
      try image.write(to: staging)
      _ = try catalog.commit(record, downloadedFile: staging)
      let library = FileLibrary(storageRoot: root)
      let store = AppStore(testLibrary: library)
      store.adoptUITest(account: account, space: nil, items: [], sampleMode: false)
      try library.restore(accounts: [account])
      library.admit(account.id)
      library.selectAccount(account.id)
      let scene = store.appLock.registerScene(state: .active, at: 0)
      return (store, account, scene, catalog, record, image)
    }
  }
#endif
