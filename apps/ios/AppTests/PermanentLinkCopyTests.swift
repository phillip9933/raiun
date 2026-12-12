#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class PermanentLinkCopyTests: XCTestCase {
    func testOnlyOrdinaryKnownSpaceItemsAreOffered() throws {
      let folder = try XCTUnwrap(UITestFiles.items.first { $0.isFolder })
      let file = try XCTUnwrap(UITestFiles.items.first { !$0.isFolder })
      XCTAssertTrue(PermanentLinkCopy.supports(folder, space: UITestFiles.space))
      XCTAssertTrue(PermanentLinkCopy.supports(file, space: UITestFiles.space))
      XCTAssertFalse(PermanentLinkCopy.supports(file, space: nil))
      let unknown = CloudSpace(
        id: "unknown", name: "Unknown", davRoot: UITestFiles.root, rootItemID: "other")
      XCTAssertFalse(PermanentLinkCopy.supports(folder, space: unknown))
      for name in ["folder.vault/notes.txt", "private.VAULT"] {
        let encrypted = CloudItem(
          id: "protected", name: "notes.txt", url: UITestFiles.root.appendingPathComponent(name),
          isFolder: false, size: 1, modifiedAt: nil, etag: "\"v1\"")
        XCTAssertFalse(PermanentLinkCopy.supports(encrypted, space: UITestFiles.space))
      }
    }

    func testLeavingSceneRevokesPendingCopyEvenOnReturn() throws {
      let h = try AppLockHostedHarness(self)
      let item = try XCTUnwrap(UITestFiles.items.first { !$0.isFolder })
      h.store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [item], sampleMode: false)
      let request = try XCTUnwrap(PermanentLinkCopy(item: item, scene: h.scene, store: h.store))
      XCTAssertTrue(request.isCurrent(in: h.store))
      h.access.sceneChanged(h.scene, to: .inactive, at: 1)
      XCTAssertFalse(request.isCurrent(in: h.store))
      h.access.sceneChanged(h.scene, to: .active, at: 2)
      XCTAssertFalse(request.isCurrent(in: h.store))
      XCTAssertNil(PermanentLinkCopy(item: item, scene: nil, store: h.store))
    }
  }
#endif
