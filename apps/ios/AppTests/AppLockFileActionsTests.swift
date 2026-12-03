#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AppLockFileActionsTests: XCTestCase {
    func testOnlyReadyEnabledActiveScopeCanOpenActions() async throws {
      let enabled = try await make(.enabledSuccess)
      var actions = AppLockFileActions()
      XCTAssertFalse(actions.open(UITestFiles.items[2], in: enabled.store, active: true))
      enabled.store.appLock.requestUnlock(from: enabled.scene)
      await enabled.store.appLock.waitForReadmission()
      XCTAssertTrue(enabled.store.contentIsReady)
      XCTAssertFalse(actions.open(UITestFiles.items[2], in: enabled.store, active: false))
      XCTAssertTrue(actions.open(UITestFiles.items[2], in: enabled.store, active: true))
      let disabled = try await make(.disabled)
      XCTAssertTrue(disabled.store.contentIsReady)
      XCTAssertFalse(actions.open(UITestFiles.items[2], in: disabled.store, active: true))
      XCTAssertNil(actions.target)
    }

    func testDispatchConsumesOnceAndLateDismissalCannotClearNewTarget() async throws {
      let h = try await ready()
      var actions = AppLockFileActions()
      XCTAssertTrue(actions.open(UITestFiles.items[2], in: h.store, active: true))
      let first = try XCTUnwrap(actions.target)
      XCTAssertTrue(actions.consume(first.id, in: h.store, active: true))
      XCTAssertFalse(actions.consume(first.id, in: h.store, active: true))
      XCTAssertTrue(actions.open(UITestFiles.items[3], in: h.store, active: true))
      let second = try XCTUnwrap(actions.target)
      actions.dismiss(first.id)
      XCTAssertEqual(actions.target?.id, second.id)
      XCTAssertFalse(actions.consume(first.id, in: h.store, active: true))
      XCTAssertEqual(actions.target?.id, second.id)
      actions.dismiss(second.id)
      XCTAssertNil(actions.target)
    }

    func testInactivityRefusesDispatchAndClearsTheCapturedTarget() async throws {
      let h = try await ready()
      var actions = AppLockFileActions()
      XCTAssertTrue(actions.open(UITestFiles.items[2], in: h.store, active: true))
      let target = try XCTUnwrap(actions.target)
      XCTAssertFalse(target.isCurrent(in: h.store, active: false))
      XCTAssertFalse(actions.consume(target.id, in: h.store, active: false))
      XCTAssertNil(actions.target)
    }

    func testLockedTargetNeverRevivesAfterIdenticalFilesAreRestored() async throws {
      let h = try await ready()
      var actions = AppLockFileActions()
      XCTAssertTrue(actions.open(UITestFiles.items[2], in: h.store, active: true))
      let target = try XCTUnwrap(actions.target)
      h.store.appLock.lock()
      await h.store.appLock.waitForReadmission()
      XCTAssertFalse(target.isCurrent(in: h.store, active: true))
      h.store.appLock.requestUnlock(from: h.scene)
      await h.store.appLock.waitForReadmission()
      XCTAssertEqual(h.store.items, UITestFiles.items)
      XCTAssertFalse(target.isCurrent(in: h.store, active: true))
      XCTAssertFalse(actions.consume(target.id, in: h.store, active: true))
      XCTAssertNil(actions.target)
      XCTAssertTrue(actions.open(UITestFiles.items[2], in: h.store, active: true))
      XCTAssertTrue(try XCTUnwrap(actions.target).isCurrent(in: h.store, active: true))
    }

    func testEveryCapturedScopeFieldAndCanonicalItemBytesAreCompared() async throws {
      let h = try await ready()
      let original = UITestFiles.items[3]
      let target = try XCTUnwrap(
        AppLockFileActionTarget(item: original, store: h.store, active: true))
      let account = try XCTUnwrap(h.store.selectedAccount)
      let space = try XCTUnwrap(h.store.selectedSpace)
      let generation = h.store.contextGeneration
      @MainActor func matches(
        account candidateAccount: SavedAccount? = nil, space candidateSpace: CloudSpace? = nil,
        folder: URL? = nil, item: CloudItem? = nil, epoch: UUID? = nil
      ) -> Bool {
        target.matches(
          account: candidateAccount ?? account, space: candidateSpace ?? space,
          folder: folder ?? h.store.folder, item: item ?? original, generation: epoch ?? generation)
      }
      XCTAssertTrue(matches())
      let changedAccount = SavedAccount(
        id: account.id, server: account.server, username: "replacement",
        displayName: account.displayName)
      XCTAssertFalse(matches(account: changedAccount))
      let changedSpace = CloudSpace(
        id: space.id, name: "Changed", davRoot: space.davRoot, rootItemID: space.rootItemID)
      XCTAssertFalse(matches(space: changedSpace))
      XCTAssertFalse(matches(folder: space.davRoot.appendingPathComponent("other")))
      XCTAssertFalse(
        target.matches(
          account: account, space: space, folder: nil, item: original, generation: generation))
      XCTAssertFalse(matches(epoch: UUID()))
      let alias = CloudItem(
        id: original.id, name: original.name.replacingOccurrences(of: "K", with: "\u{212a}"),
        url: original.url, isFolder: original.isFolder, size: original.size,
        modifiedAt: original.modifiedAt, etag: original.etag, permissions: original.permissions)
      XCTAssertEqual(original, alias)
      XCTAssertFalse(target.matches(alias))
      XCTAssertFalse(matches(item: alias))
      let another = try await ready()
      XCTAssertFalse(target.isCurrent(in: another.store, active: true))
    }

    private func ready() async throws -> (store: AppStore, scene: AppLockSceneState.ID) {
      let h = try await make(.enabledSuccess)
      h.store.appLock.requestUnlock(from: h.scene)
      await h.store.appLock.waitForReadmission()
      XCTAssertTrue(h.store.contentIsReady)
      return h
    }

    private func make(_ mode: AppLockUITestFixture.Mode) async throws
      -> (store: AppStore, scene: AppLockSceneState.ID)
    {
      let store = try XCTUnwrap(
        AppLockUITestFixture.makeRequestedStore(
          arguments: ["--ui-testing", "--ui-app-lock", mode.rawValue, "--ui-theme", "light"]))
      let fixture = try XCTUnwrap(store.appLockUITestFixture)
      let root = fixture.root
      addTeardownBlock {
        await MainActor.run { store.appLock.lock() }
        await store.appLock.waitForReadmission()
        try FileManager.default.removeItem(at: root)
      }
      let scene = store.appLock.registerScene(
        state: .active, at: ProcessInfo.processInfo.systemUptime)
      // Bootstrap is owned by the fixture's ordinary controller path.
      await store.restore()
      return (store, scene)
    }
  }
#endif
