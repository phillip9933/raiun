#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class OrdinaryFileFavoriteBatchTests: XCTestCase {
    func testTwoFavoritesShareOneOperationAndOneInventoryRefreshWithoutChangingFolderScope()
      async throws
    {
      let h = try FavoritesHarness(test: self)
      let files = installTwoFiles(h)
      h.install(snapshot: { try await h.data.snapshot() })
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileFavoriteBatch(files, scene: scene)
      let generation = h.store.contextGeneration
      let result = await h.store.addFavorites(scope)
      XCTAssertEqual(result, .init(requested: 2, acknowledged: 2, status: .completed))
      let actions = await h.effects.actions
      let snapshots = await h.effects.snapshots
      XCTAssertEqual(actions, [true, true])
      XCTAssertEqual(snapshots, 1)
      XCTAssertEqual(h.store.contextGeneration, generation)
      XCTAssertNoThrow(try scope.requireCurrent(in: h.store))
      XCTAssertEqual(h.store.favorites.provenance, .checked)
    }

    func testFolderDepartureDuringAuthorizationCannotMutateOrQueueTheNextFile() async throws {
      let h = try FavoritesHarness(test: self)
      let files = installTwoFiles(h)
      let gate = FavoritesGate<AccessCredential>()
      defer { Task { await gate.release(.bearer("fixture-only")) } }
      h.install(snapshot: { try await h.data.snapshot() }, authorization: { await gate.value() })
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileFavoriteBatch(files, scene: scene)
      let work = Task { await h.store.addFavorites(scope) }
      try await gate.entered()
      await h.store.goBack()
      await gate.release(.bearer("fixture-only"))
      let result = await work.value
      let actions = await h.effects.actions
      let snapshots = await h.effects.snapshots
      XCTAssertEqual(result, .init(requested: 2, acknowledged: 0, status: .cancelled))
      XCTAssertTrue(actions.isEmpty)
      XCTAssertEqual(snapshots, 0)
    }

    func testOwnerSceneRevisionCannotBeRevivedByAnotherActiveSceneOrReadmission() throws {
      let h = try FavoritesHarness(test: self)
      let files = installTwoFiles(h)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      let scope = try h.store.captureOrdinaryFileFavoriteBatch(files, scene: scene)
      h.store.appLock.sceneChanged(scene, to: .background, at: 1)
      _ = h.store.appLock.registerScene(state: .active, at: 1)
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
      h.store.appLock.sceneChanged(scene, to: .active, at: 2)
      XCTAssertThrowsError(try scope.requireCurrent(in: h.store))
    }

    func testDuplicateOrWeakVersionSelectionIsRejectedBeforeStartingWork() throws {
      let h = try FavoritesHarness(test: self)
      let files = installTwoFiles(h)
      let scene = h.store.appLock.registerScene(state: .active, at: 0)
      XCTAssertThrowsError(
        try h.store.captureOrdinaryFileFavoriteBatch([files[0], files[0]], scene: scene))
      let weak = CloudItem(
        id: "weak", name: "Weak.txt", url: h.data.space.davRoot.appendingPathComponent("Weak.txt"),
        isFolder: false, size: 1, modifiedAt: nil, etag: "W/\"v1\"")
      XCTAssertThrowsError(try h.store.captureOrdinaryFileFavoriteBatch([weak], scene: scene))
    }

    private func installTwoFiles(_ h: FavoritesHarness) -> [CloudItem] {
      let other = CloudItem(
        id: "other", name: "Other.txt",
        url: h.data.space.davRoot.appendingPathComponent("Other.txt"), isFolder: false, size: 1,
        modifiedAt: nil, etag: "\"v1\"")
      let files = [h.data.item, other]
      h.store.adoptUITest(
        account: h.data.account, space: h.data.space, items: files, sampleMode: false)
      return files
    }
  }
#endif
