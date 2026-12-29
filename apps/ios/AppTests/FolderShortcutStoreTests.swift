import Foundation
import RaiunCore
import Security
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
      try await store.withSavedShortcut(UUID(), context: context) { _, _ in
        XCTFail("A sealed app must not publish an ordinary folder.")
      }
      XCTFail("A replay must first obtain App Lock admission.")
    } catch {
      XCTAssertEqual(error as? AppLockAccessError, .unavailable)
    }
  }

  @MainActor
  func testResavePreservesTheCodeAndRemovalRevokesIt() throws {
    let server = URL(string: "https://shortcut.example.test")!
    let account = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let space = CloudSpace(
      id: "space", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/space"),
      rootItemID: "root")
    let folder = CloudItem(
      id: "folder", name: "Folder", url: space.davRoot.appendingPathComponent("Folder"),
      isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    let store = makeKeychainStore()
    defer { XCTAssertNoThrow(try store.remove(accountID: account.id), "Fixture cleanup") }

    let old = try SavedShortcut(account: account, space: space, item: folder)
    XCTAssertEqual(try store.save(old, account: account), old.id)
    let code = old.id.uuidString
    let foreign = CloudAccount(id: UUID().uuidString, server: server, displayName: "Other account")
    func resolveCode(in account: CloudAccount) throws -> SavedShortcut {
      try SavedShortcutRequest.deliverItem(code: code)
      let request = try XCTUnwrap(SavedShortcutRequest.pending())
      XCTAssertTrue(request.claim())
      guard case .savedItem(let id) = request.route else {
        throw FolderShortcutError.unavailable
      }
      return try store.read(id: id, account: account)
    }
    XCTAssertEqual(try resolveCode(in: account).id, old.id)
    XCTAssertThrowsError(try resolveCode(in: foreign)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }

    let refreshed = CloudItem(
      id: folder.id, name: "Updated label", url: folder.url,
      isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    let replacement = try SavedShortcut(account: account, space: space, item: refreshed)
    XCTAssertEqual(try store.save(replacement, account: account), old.id)
    XCTAssertEqual(try resolveCode(in: account).displayName, "Updated label")
    XCTAssertEqual(try store.all(account: account).map(\.id), [old.id])
    XCTAssertThrowsError(try store.read(id: replacement.id, account: account)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }

    _ = try store.remove(id: old.id, account: account)
    XCTAssertThrowsError(try resolveCode(in: account)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
  }

  @MainActor
  func testLegacyFolderSlotMigratesToMixedItemsAndOnlySelectedRemoval() throws {
    let server = URL(string: "https://shortcut.example.test")!
    let account = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let space = CloudSpace(
      id: "space", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/space"),
      rootItemID: "root")
    let store = makeKeychainStore()
    defer { XCTAssertNoThrow(try store.remove(accountID: account.id), "Fixture cleanup") }
    func record(_ name: String, isFolder: Bool = true) throws -> SavedShortcut {
      try SavedShortcut(
        account: account, space: space,
        item: CloudItem(
          id: "id-\(name)", name: name, url: space.davRoot.appendingPathComponent(name),
          isFolder: isFolder, size: nil, modifiedAt: nil, etag: nil))
    }
    let legacy = try record("Old folder")
    let raw = try JSONEncoder().encode(legacy)
    var oldFields = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
    oldFields["folderLabel"] = nil
    oldFields["spaceLabel"] = nil
    let oldData = try JSONSerialization.data(withJSONObject: oldFields)
    let attributes: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: "app.raiun.ios.folder-shortcut",
      kSecAttrAccount: account.id, kSecAttrSynchronizable: false,
      kSecValueData: oldData, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let legacyStatus = SecItemAdd(attributes as CFDictionary, nil)
    guard legacyStatus == errSecSuccess else {
      XCTFail("Legacy fixture SecItemAdd returned OSStatus \(legacyStatus).")
      return
    }
    XCTAssertEqual(try store.all(account: account).map(\.displayName), ["Old folder"])

    let other = try record("New file", isFolder: false)
    try store.save(other, account: account)
    let foreign = CloudAccount(id: UUID().uuidString, server: server, displayName: "Other account")
    XCTAssertThrowsError(try store.read(id: legacy.id, account: foreign)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
    XCTAssertThrowsError(try store.save(legacy, account: foreign)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
    XCTAssertThrowsError(try store.remove(id: legacy.id, account: foreign)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
    XCTAssertEqual(try store.all(account: account).map(\.id), [other.id, legacy.id])
    XCTAssertEqual(try store.all(account: account).map(\.isFolder), [false, true])
    XCTAssertEqual(try store.read(id: other.id, account: account).spaceLabel, "Personal")
    XCTAssertEqual(try store.remove(id: legacy.id, account: account).map(\.id), [other.id])
    XCTAssertThrowsError(try store.read(id: legacy.id, account: account)) {
      XCTAssertEqual($0 as? FolderShortcutError, .unavailable)
    }
    XCTAssertTrue(try store.remove(id: other.id, account: account).isEmpty)
    XCTAssertTrue(try store.all(account: account).isEmpty)
  }

  @MainActor
  private func makeKeychainStore(
    file: StaticString = #filePath, line: UInt = #line
  ) -> FolderShortcutStore {
    #if DEBUG
      return FolderShortcutStore(reportKeychainFailure: { operation, status in
        XCTFail("\(operation) returned OSStatus \(status).", file: file, line: line)
      })
    #else
      return FolderShortcutStore()
    #endif
  }
}
