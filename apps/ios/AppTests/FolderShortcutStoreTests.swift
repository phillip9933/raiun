import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderShortcutStoreTests: XCTestCase {
  @MainActor
  func testSealedAppStoreDoesNotPublishShortcutLocation() async {
    let store = AppStore()
    let account = SavedAccount(
      id: UUID().uuidString, server: URL(string: "https://shortcut.example.test")!,
      username: "synthetic", displayName: "Synthetic")
    let context = AccountSearchContext(account: account, generation: store.contextGeneration)
    do {
      try await store.withSavedFolderShortcut(UUID(), context: context) { _, _ in
        XCTFail("A sealed app must not publish an ordinary folder.")
      }
      XCTFail("A replay must first obtain App Lock admission.")
    } catch {
      XCTAssertEqual(error as? AppLockAccessError, .unavailable)
    }
  }

  @MainActor
  func testReplacementAndRemovalRevokeOpaqueIDs() throws {
    let server = URL(string: "https://shortcut.example.test")!
    let account = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let space = CloudSpace(
      id: "space", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/space"),
      rootItemID: "root")
    let folder = CloudItem(
      id: "folder", name: "Folder", url: space.davRoot.appendingPathComponent("Folder"),
      isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    let store = FolderShortcutStore()
    defer { try? store.remove(accountID: account.id) }

    let old = try SavedFolderShortcut(account: account, space: space, folder: folder)
    try store.save(old, account: account)
    XCTAssertEqual(try store.read(id: old.id, account: account).id, old.id)

    let replacement = try SavedFolderShortcut(account: account, space: space, folder: folder)
    try store.save(replacement, account: account)
    XCTAssertThrowsError(try store.read(id: old.id, account: account)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
    XCTAssertEqual(try store.read(id: replacement.id, account: account).id, replacement.id)

    try store.remove(accountID: account.id)
    XCTAssertThrowsError(try store.read(id: replacement.id, account: account)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
  }
}
