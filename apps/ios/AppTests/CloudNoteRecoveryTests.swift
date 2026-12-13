import Foundation
import XCTest

@testable import Raiun

final class CloudNoteRecoveryTests: XCTestCase {
  private let generation = UUID()
  private let epoch = UUID()
  private let edit = Data("test edit 📝".utf8)

  private func key(
    _ scene: AppLockSceneState.ID, account: String = "account", root: String = "root",
    item: String = "item", url: String = "note.ocnote", version: String = "v1",
    source: String = "source", draft: UUID? = nil, generation: UUID? = nil, epoch: UUID? = nil
  ) -> CloudNoteRecovery.Key {
    CloudNoteRecovery.Key(
      scene: scene, generation: generation ?? self.generation, lockEpoch: epoch ?? self.epoch,
      resource: [account, root, item].map { Data($0.utf8) }, url: Data(url.utf8),
      version: Data(version.utf8), source: Data(source.utf8), draftRevision: draft)
  }

  func testTemporaryInterruptionChangesSceneRevisionButRetainsLatestUnsavedBytes() {
    var scenes = AppLockSceneState()
    let scene = scenes.register(.active)
    let revision = scenes.activeRevision(of: scene)
    var recovery = CloudNoteRecovery()
    let first = key(scene)
    recovery.record(Data("first".utf8), for: first, savedBytes: first.source)
    recovery.record(edit, for: first, savedBytes: first.source)
    scenes.update(scene, to: .inactive)
    XCTAssertNil(scenes.activeRevision(of: scene))
    scenes.update(scene, to: .active)
    XCTAssertNotEqual(revision, scenes.activeRevision(of: scene))
    XCTAssertEqual(recovery.restored(for: key(scene)), edit)
  }

  func testAccountSwitchAndReturnCannotRecoverPreviousSession() {
    var scenes = AppLockSceneState()
    let scene = scenes.register(.active)
    let first = key(scene, account: "é")
    var recovery = CloudNoteRecovery()
    recovery.record(edit, for: first, savedBytes: first.source)
    XCTAssertNil(recovery.restored(for: key(scene, account: "another")))
    XCTAssertNil(recovery.restored(for: key(scene, account: "e\u{301}")))
    XCTAssertNil(recovery.restored(for: key(scene, account: "é", generation: UUID())))
    recovery.clearAll()
    XCTAssertNil(recovery.restored(for: first))
  }

  func testRefusesChangedScopeVersionOriginalOrDraft() {
    var scenes = AppLockSceneState()
    let scene = scenes.register(.active)
    let first = key(scene)
    var recovery = CloudNoteRecovery()
    recovery.record(edit, for: first, savedBytes: first.source)
    for other in [
      key(scenes.register(.active)), key(scene, epoch: UUID()), key(scene, root: "other"),
      key(scene, item: "other"), key(scene, url: "renamed.ocnote"), key(scene, version: "v2"),
      key(scene, source: "changed"), key(scene, draft: UUID()),
    ] {
      XCTAssertNil(recovery.restored(for: other))
      recovery.discard(other)
    }
    XCTAssertEqual(recovery.restored(for: first), edit)
  }

  func testUndoOrExplicitDiscardRemovesOnlyTheRecoveredEdit() {
    var scenes = AppLockSceneState()
    let scene = scenes.register(.active)
    let first = key(scene, draft: UUID())
    let saved = Data("manual draft".utf8)
    var recovery = CloudNoteRecovery()
    recovery.record(edit, for: first, savedBytes: saved)
    XCTAssertNil(recovery.restored(for: key(scene, draft: UUID())))
    recovery.record(saved, for: first, savedBytes: saved)
    XCTAssertNil(recovery.restored(for: first))
    recovery.record(Data(), for: first, savedBytes: saved)
    XCTAssertEqual(recovery.restored(for: first), Data())
    recovery.discard(first)
    XCTAssertNil(recovery.restored(for: first))
  }

  func testOneSlotPerSceneAndBackgroundClearsOnlyThatScene() {
    var scenes = AppLockSceneState()
    let first = key(scenes.register(.active))
    let second = key(scenes.register(.active))
    let third = key(first.scene, item: "another")
    var recovery = CloudNoteRecovery()
    for target in [first, second, third] {
      recovery.record(edit, for: target, savedBytes: target.source)
    }
    XCTAssertNil(recovery.restored(for: first))
    XCTAssertEqual(recovery.restored(for: third), edit)
    recovery.clear(scene: first.scene)
    XCTAssertNil(recovery.restored(for: third))
    XCTAssertEqual(recovery.restored(for: second), edit)
  }

  func testMalformedAndOversizedChangesCannotReplaceLastValidCopy() {
    var scenes = AppLockSceneState()
    let first = key(scenes.register(.active))
    var recovery = CloudNoteRecovery()
    recovery.record(edit, for: first, savedBytes: first.source)
    for invalid in [
      Data([0xff]), Data([0xef, 0xbb, 0xbf]),
      Data(repeating: 65, count: OCNoteImport.maximumBytes + 1),
    ] {
      recovery.record(invalid, for: first, savedBytes: first.source)
      XCTAssertEqual(recovery.restored(for: first), edit)
    }
  }
}

#if DEBUG && canImport(UIKit)
  @MainActor
  final class CloudNoteInterruptionTests: XCTestCase {
    func testSwitchingSyntheticAccountsClearsTheWindowEvenWhenSwitchingBack() async throws {
      let first = UITestFiles.account
      let second = SavedAccount(
        id: "22222222-2222-4222-8222-222222222222",
        server: UITestFiles.server, username: "second", displayName: "Second")
      let h = try AppLockHostedHarness(self, accounts: [first, second])
      await h.store.restore()
      await h.store.selectAccount(first)
      XCTAssertEqual(h.store.selectedAccount, first)
      let key = CloudNoteRecovery.Key(
        scene: h.scene, generation: h.store.contextGeneration,
        lockEpoch: h.access.presentationIdentity, resource: [Data(first.id.utf8)],
        url: Data("demo.ocnote".utf8), version: Data("v1".utf8), source: Data(), draftRevision: nil)
      h.store.cloudNoteRecovery.record(Data("edit".utf8), for: key, savedBytes: key.source)
      XCTAssertNotNil(h.store.cloudNoteRecovery.restored(for: key))
      await h.store.selectAccount(second)
      XCTAssertEqual(h.store.selectedAccount, second)
      XCTAssertNil(h.store.cloudNoteRecovery.restored(for: key))
      await h.store.selectAccount(first)
      XCTAssertEqual(h.store.selectedAccount, first)
      XCTAssertNil(h.store.cloudNoteRecovery.restored(for: key))
    }

    func testSceneLifecycleKeepsOnlyTemporaryInactivityRecoverable() async throws {
      let h = try AppLockHostedHarness(self)
      await h.store.restore()
      let time = ProcessInfo.processInfo.systemUptime
      let revision = try XCTUnwrap(h.access.ownerSceneRevision(h.scene))
      let key = CloudNoteRecovery.Key(
        scene: h.scene, generation: h.store.contextGeneration,
        lockEpoch: h.access.presentationIdentity, resource: [Data("synthetic".utf8)],
        url: Data("demo.ocnote".utf8), version: Data("v1".utf8), source: Data(), draftRevision: nil)
      let bytes = Data("edit".utf8)
      h.store.cloudNoteRecovery.record(bytes, for: key, savedBytes: key.source)
      h.access.sceneChanged(h.scene, to: .inactive, at: time)
      XCTAssertNil(h.access.ownerSceneRevision(h.scene))
      h.access.sceneChanged(h.scene, to: .active, at: time + 1)
      XCTAssertNotEqual(try XCTUnwrap(h.access.ownerSceneRevision(h.scene)), revision)
      XCTAssertEqual(h.access.presentationIdentity, key.lockEpoch)
      XCTAssertEqual(h.store.contextGeneration, key.generation)
      XCTAssertEqual(h.store.cloudNoteRecovery.restored(for: key), bytes)
      h.access.sceneChanged(h.scene, to: .background, at: time + 2)
      XCTAssertNil(h.store.cloudNoteRecovery.restored(for: key))
      h.access.sceneChanged(h.scene, to: .active, at: time + 3)
      h.store.cloudNoteRecovery.record(bytes, for: key, savedBytes: key.source)
      h.access.unregisterScene(h.scene, at: time + 4)
      XCTAssertNil(h.store.cloudNoteRecovery.restored(for: key))
    }
  }
#endif
