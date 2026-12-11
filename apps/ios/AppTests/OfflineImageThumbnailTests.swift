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

    func testCommittedMP4ProvidesOfflinePosterAndRetiresWhenTheOwnerLeaves() async throws {
      let file = try await SavedVideoPosterAccessTests.makeTinyMP4()
      defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
      let (store, _, scene, _, record, _) = try fixture(
        media: Data(contentsOf: file), name: "clip.mp4")
      XCTAssertNil(store.fileVersionsContext(for: record.item))
      let access = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: record, scene: scene, store: store))
      let thumbnails = BrowserThumbnails()
      await thumbnails.load(
        access.key, current: { access.isCurrent(in: store, records: store.library.offline) },
        readSavedVideoPoster: { try await access.poster(in: store) },
        readSaved: { try await access.bytes(in: store) },
        read: {
          XCTFail("An Offline poster must not read from the server")
          return nil
        })
      let poster = try XCTUnwrap(thumbnails.images[access.key])
      XCTAssertGreaterThan(poster.width, 0)
      XCTAssertLessThanOrEqual(poster.width, SavedVideoPosterAccess.maximumDimension)
      let videoBytes = try await access.bytes(in: store)
      XCTAssertNil(videoBytes)

      store.appLock.sceneChanged(scene, to: .inactive, at: 1)
      XCTAssertFalse(access.isCurrent(in: store, records: store.library.offline))
      let retiredPoster = try await access.poster(in: store)
      XCTAssertNil(retiredPoster)
    }

    func testFavoriteThumbnailRequiresOneMatchingSavedRevisionAndAnActiveOwner() async throws {
      let (store, account, scene, _, record, bytes) = try fixture()
      let space = CloudSpace(
        id: record.spaceID, name: "Personal", davRoot: record.item.url.deletingLastPathComponent(),
        rootItemID: "root")
      let row = FavoriteRow(
        locator: .layoutFixture(accountID: account.id, space: space, item: record.item))
      let saved = try XCTUnwrap(
        row.savedThumbnail(account: account, records: store.library.offline))
      XCTAssertEqual(saved, record)
      let access = try XCTUnwrap(
        OfflineImageThumbnailAccess(record: saved, scene: scene, store: store))
      let actual = try await access.bytes(in: store)
      XCTAssertEqual(actual, bytes)
      XCTAssertNil(row.savedThumbnail(account: account, records: []))
      XCTAssertNil(row.savedThumbnail(account: account, records: [saved, saved]))
      for other in [
        OfflineRecord(accountID: "other", item: record.item, spaceID: record.spaceID),
        OfflineRecord(accountID: account.id, item: record.item, spaceID: "other"),
      ] {
        XCTAssertNil(row.savedThumbnail(account: account, records: [other]))
      }
      for (name, size) in [("renamed.png", bytes.count), ("photo.png", bytes.count + 1)] {
        let item = CloudItem(
          id: record.item.id, name: name, url: space.davRoot.appendingPathComponent(name),
          isFolder: false, size: Int64(size), modifiedAt: nil, etag: nil)
        let stale = OfflineRecord(accountID: account.id, item: item, spaceID: space.id)
        XCTAssertNil(row.savedThumbnail(account: account, records: [stale]))
      }
      store.appLock.sceneChanged(scene, to: .inactive, at: 1)
      let retired = try await access.bytes(in: store)
      XCTAssertNil(retired)
    }

    private func fixture(media: Data? = nil, name: String = "photo.png") throws -> (
      AppStore, SavedAccount, AppLockSceneState.ID, OfflineCatalog, OfflineRecord, Data
    ) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let account = SavedAccount(
        id: UUID().uuidString, server: URL(string: "https://cloud.example.invalid")!,
        username: "synthetic", displayName: "Synthetic")
      let data =
        try media
        ?? XCTUnwrap(
          UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            context.cgContext.setFillColor(UIColor.blue.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
          }.pngData())
      let item = CloudItem(
        id: "media", name: name,
        url: account.server.appendingPathComponent("dav/spaces/saved").appendingPathComponent(name),
        isFolder: false, size: Int64(data.count), modifiedAt: nil, etag: "\"v1\"")
      let record = OfflineRecord(accountID: account.id, item: item, spaceID: "saved")
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline"))
      let staging = try catalog.stagingURL(for: record)
      try data.write(to: staging)
      _ = try catalog.commit(record, downloadedFile: staging)
      let library = FileLibrary(storageRoot: root)
      let store = AppStore(testLibrary: library)
      store.adoptUITest(account: account, space: nil, items: [], sampleMode: false)
      try library.restore(accounts: [account])
      library.admit(account.id)
      library.selectAccount(account.id)
      let scene = store.appLock.registerScene(state: .active, at: 0)
      return (store, account, scene, catalog, record, data)
    }
  }
#endif
