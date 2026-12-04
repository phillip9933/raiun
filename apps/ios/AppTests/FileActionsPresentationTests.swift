#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class FileActionsPresentationTests: XCTestCase {
    func testFoldersAndEncryptedMetadataRemainGeneralActionsTargets() throws {
      let h = FileVersionsTestHarness()
      for item in [h.item, h.file(folder: true), h.file(etag: nil, size: nil, encrypted: true)] {
        h.store.adoptUITest(account: h.account, space: h.space, items: [item], sampleMode: true)
        var presentation = FileActionsPresentation()
        XCTAssertTrue(presentation.open(item, in: h.store, active: true))
        let target = try XCTUnwrap(presentation.target)
        XCTAssertTrue(target.matches(item))
        XCTAssertTrue(target.isCurrent(in: h.store))
        XCTAssertTrue(presentation.consume(target.id, in: h.store, active: true))
        XCTAssertFalse(presentation.consume(target.id, in: h.store, active: true))
        XCTAssertNil(presentation.target)
      }
    }

    func testCancelAndOldDismissalCannotClearOrConsumeASuccessor() throws {
      let h = FileVersionsTestHarness()
      var presentation = FileActionsPresentation()
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let first = try XCTUnwrap(presentation.target)
      XCTAssertFalse(presentation.open(h.item, in: h.store, active: true))
      XCTAssertEqual(presentation.target?.id, first.id)
      presentation.dismiss(first.id)
      XCTAssertFalse(presentation.consume(first.id, in: h.store, active: true))
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let second = try XCTUnwrap(presentation.target)
      XCTAssertNotEqual(first.id, second.id)
      presentation.dismiss(first.id)
      XCTAssertEqual(presentation.target?.id, second.id)
      var effects = 0
      if presentation.consume(first.id, in: h.store, active: true) { effects += 1 }
      if presentation.consume(second.id, in: h.store, active: true) { effects += 1 }
      if presentation.consume(second.id, in: h.store, active: true) { effects += 1 }
      XCTAssertEqual(effects, 1)
    }

    func testAcceptedSelectionWaitsForDismissalAndCanOnlyDispatchOnce() throws {
      let h = FileVersionsTestHarness()
      var presentation = FileActionsPresentation()
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let target = try XCTUnwrap(presentation.target)
      var effects = 0
      presentation.select(target.id, in: h.store, active: true) { effects += 1 }
      presentation.select(target.id, in: h.store, active: true) { effects += 100 }
      presentation.dismiss(target.id)
      XCTAssertEqual(effects, 0)
      XCTAssertNil(presentation.target)
      XCTAssertFalse(presentation.open(h.item, in: h.store, active: true))
      let selection = try XCTUnwrap(presentation.takeSelection(in: h.store, active: true))
      selection()
      XCTAssertEqual(effects, 1)
      XCTAssertNil(presentation.takeSelection(in: h.store, active: true))
    }

    func testPendingSelectionCannotDispatchAfterInvalidationOrItemRemoval() throws {
      let h = FileVersionsTestHarness()
      var presentation = FileActionsPresentation()
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let invalidated = try XCTUnwrap(presentation.target)
      presentation.select(invalidated.id, in: h.store, active: true) {
        XCTFail("An invalidated action was dispatched.")
      }
      presentation.dismiss()
      XCTAssertNil(presentation.takeSelection(in: h.store, active: true))

      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let removed = try XCTUnwrap(presentation.target)
      presentation.select(removed.id, in: h.store, active: true) {
        XCTFail("An action on a removed file was dispatched.")
      }
      h.store.publishRelocationItems([], generation: h.store.contextGeneration)
      XCTAssertNil(presentation.takeSelection(in: h.store, active: true))
    }

    func testSameAccountReadmissionCannotReviveAnOldDialog() async throws {
      let h = FileVersionsTestHarness()
      var presentation = FileActionsPresentation()
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let old = try XCTUnwrap(presentation.target)
      // Sample mode prevents discovery; the real selection is the generation boundary.
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: true)
      let generation = h.store.contextGeneration
      await h.store.selectAccount(h.account)
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: true)
      XCTAssertNotEqual(h.store.contextGeneration, generation)
      XCTAssertFalse(old.isCurrent(in: h.store))
      XCTAssertFalse(presentation.consume(old.id, in: h.store, active: true))
      XCTAssertNil(presentation.target)
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      XCTAssertNotEqual(presentation.target?.id, old.id)
    }

    func testCurrentGenerationDoesNotHideByteDistinctAccountOrSpaceAliases() throws {
      let h = FileVersionsTestHarness()
      let accountAlias = SavedAccount(
        id: "cafe\u{301}", server: h.account.server, username: h.account.username,
        displayName: h.account.displayName)
      XCTAssertEqual(accountAlias, h.account)
      let session = AccountSearchContext(
        account: accountAlias, generation: h.store.contextGeneration)
      XCTAssertTrue(h.store.searchContextIsCurrent(session))
      let wrongAccount = FileActionsTarget(
        session: session, space: h.space, folder: h.store.folder, item: h.item)
      XCTAssertFalse(wrongAccount.isCurrent(in: h.store))
      let wrongFolder = FileActionsTarget(
        session: try XCTUnwrap(h.store.searchContext()), space: h.space,
        folder: h.space.davRoot.appendingPathComponent("other"), item: h.item)
      XCTAssertFalse(wrongFolder.isCurrent(in: h.store))
      let space = CloudSpace(
        id: "caf\u{e9}", name: h.space.name, davRoot: h.space.davRoot,
        rootItemID: h.space.rootItemID)
      h.store.adoptUITest(account: h.account, space: space, items: [h.item], sampleMode: true)
      let spaceAlias = CloudSpace(
        id: "cafe\u{301}", name: space.name, davRoot: space.davRoot, rootItemID: space.rootItemID)
      XCTAssertEqual(space, spaceAlias)
      let wrongSpace = FileActionsTarget(
        session: try XCTUnwrap(h.store.searchContext()), space: spaceAlias,
        folder: h.store.folder, item: h.item)
      XCTAssertFalse(wrongSpace.isCurrent(in: h.store))
    }

    func testByteDistinctOrChangedItemCannotBeSelectedWithinTheSameGeneration() throws {
      let h = FileVersionsTestHarness()
      let item = h.file(id: "caf\u{e9}", etag: "\"caf\u{e9}\"", permissions: "caf\u{e9}")
      for changed in [
        h.file(id: "cafe\u{301}", etag: item.etag, permissions: item.permissions),
        h.file(id: item.id, etag: "\"cafe\u{301}\"", permissions: item.permissions),
        h.file(id: item.id, etag: item.etag, permissions: "cafe\u{301}"),
        h.file(id: item.id, etag: item.etag, size: 43, permissions: item.permissions),
      ] {
        h.store.adoptUITest(account: h.account, space: h.space, items: [item], sampleMode: true)
        var presentation = FileActionsPresentation()
        XCTAssertTrue(presentation.open(item, in: h.store, active: true))
        let target = try XCTUnwrap(presentation.target)
        let generation = h.store.contextGeneration
        h.store.publishRelocationItems([changed], generation: generation)
        XCTAssertEqual(h.store.contextGeneration, generation)
        XCTAssertFalse(target.isCurrent(in: h.store))
        XCTAssertFalse(presentation.consume(target.id, in: h.store, active: true))
        XCTAssertNil(presentation.target)
      }
      let named = CloudItem(
        id: h.item.id, name: "caf\u{e9}.txt", url: h.item.url, isFolder: false,
        size: h.item.size, modifiedAt: h.item.modifiedAt, etag: h.item.etag,
        permissions: h.item.permissions)
      let alias = CloudItem(
        id: named.id, name: "cafe\u{301}.txt", url: named.url, isFolder: false,
        size: named.size, modifiedAt: named.modifiedAt, etag: named.etag,
        permissions: named.permissions)
      XCTAssertEqual(named, alias)
      h.store.adoptUITest(account: h.account, space: h.space, items: [named], sampleMode: true)
      var presentation = FileActionsPresentation()
      XCTAssertTrue(presentation.open(named, in: h.store, active: true))
      let target = try XCTUnwrap(presentation.target)
      h.store.publishRelocationItems([alias], generation: h.store.contextGeneration)
      XCTAssertFalse(presentation.consume(target.id, in: h.store, active: true))
    }

    func testBrowserPublicationInvalidatesBeforeLoadingAndCannotReviveAfterItEnds() throws {
      let h = FileVersionsTestHarness()
      var presentation = FileActionsPresentation()
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let target = try XCTUnwrap(presentation.target)
      let observation = h.store.objectWillChange.sink { presentation.dismiss() }
      let generation = h.store.contextGeneration
      try h.store.beginRelocation(generation: generation)
      XCTAssertNil(presentation.target)
      XCTAssertFalse(presentation.open(h.item, in: h.store, active: true))
      h.store.endRelocation(generation: generation)
      XCTAssertNil(presentation.target)
      XCTAssertFalse(presentation.consume(target.id, in: h.store, active: true))
      XCTAssertEqual(h.store.contextGeneration, generation)
      XCTAssertEqual(h.store.items, [h.item])
      withExtendedLifetime(observation) {}
    }

    func testSceneLossItemRemovalAndPostConsumptionChangeRefuseDispatch() throws {
      let h = FileVersionsTestHarness()
      var presentation = FileActionsPresentation()
      XCTAssertFalse(presentation.open(h.item, in: h.store, active: false))
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let first = try XCTUnwrap(presentation.target)
      XCTAssertFalse(presentation.isCurrent(in: h.store, active: false))
      presentation.dismiss()
      XCTAssertNil(presentation.target)
      XCTAssertFalse(presentation.consume(first.id, in: h.store, active: true))
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let second = try XCTUnwrap(presentation.target)
      h.store.publishRelocationItems([], generation: h.store.contextGeneration)
      XCTAssertFalse(presentation.consume(second.id, in: h.store, active: true))
      h.store.publishRelocationItems([h.item], generation: h.store.contextGeneration)
      XCTAssertTrue(presentation.open(h.item, in: h.store, active: true))
      let third = try XCTUnwrap(presentation.target)
      XCTAssertTrue(presentation.consume(third.id, in: h.store, active: true))
      h.store.adoptUITest(
        account: h.otherAccount, space: h.space, items: [h.item], sampleMode: true)
      var effects = 0
      if third.isCurrent(in: h.store) { effects += 1 }
      XCTAssertEqual(effects, 0)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
    }
  }
#endif
