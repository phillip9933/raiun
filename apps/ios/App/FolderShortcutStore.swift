import Foundation
import RaiunCore
import Security

/// One local slot per account. Replacement creates a new opaque shortcut ID.
@MainActor
struct FolderShortcutStore {
  private static let maximumBytes = 96 * 1_024

  func read(id: UUID, account: CloudAccount) throws -> SavedFolderShortcut {
    guard let record = try current(account: account), record.id == id else {
      throw FolderShortcutError.unavailable
    }
    return record
  }

  func current(account: CloudAccount) throws -> SavedFolderShortcut? {
    var query = try query(accountID: account.id)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let bytes = result as? Data,
      (1...Self.maximumBytes).contains(bytes.count),
      let record = try? JSONDecoder().decode(SavedFolderShortcut.self, from: bytes)
    else { throw FolderShortcutError.storage }
    try record.requireAccount(account)
    return record
  }

  func save(_ record: SavedFolderShortcut, account: CloudAccount) throws {
    try record.requireAccount(account)
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= Self.maximumBytes else { throw FolderShortcutError.storage }
    var query = try query(accountID: account.id)
    let values: [CFString: Any] = [
      kSecValueData: bytes, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw FolderShortcutError.storage }
    query.merge(values) { _, value in value }
    guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
      throw FolderShortcutError.storage
    }
  }

  func remove(accountID: String) throws {
    let status = SecItemDelete(try query(accountID: accountID) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw FolderShortcutError.storage
    }
  }

  private func query(accountID: String) throws -> [CFString: Any] {
    guard UUID(uuidString: accountID) != nil else { throw FolderShortcutError.unavailable }
    return [
      kSecClass: kSecClassGenericPassword, kSecAttrService: "app.raiun.ios.folder-shortcut",
      kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
    ]
  }
}
