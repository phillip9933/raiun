import Foundation
import RaiunCore
import Security

/// A bounded shelf in one device-local Keychain slot for each account.
@MainActor
struct FolderShortcutStore {
  private static let maximumBytes = 96 * 1_024
  private static let maximumRecords = 16

  #if DEBUG
    var reportKeychainFailure: ((String, OSStatus) -> Void)? = nil
  #endif

  func read(id: UUID, account: CloudAccount) throws -> SavedFolderShortcut {
    guard let record = try all(account: account).first(where: { $0.id == id }) else {
      throw FolderShortcutError.unavailable
    }
    return record
  }

  func all(account: CloudAccount) throws -> [SavedFolderShortcut] {
    var query = try query(accountID: account.id)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess else {
      throw keychainFailure("SecItemCopyMatching", status: status)
    }
    guard let bytes = result as? Data,
      (1...Self.maximumBytes).contains(bytes.count)
    else { throw FolderShortcutError.storage }
    let decoder = JSONDecoder()
    let records: [SavedFolderShortcut]
    if let shelf = try? decoder.decode([SavedFolderShortcut].self, from: bytes) {
      records = shelf
    } else if let legacy = try? decoder.decode(SavedFolderShortcut.self, from: bytes) {
      records = [legacy]
    } else {
      throw FolderShortcutError.storage
    }
    guard (1...Self.maximumRecords).contains(records.count),
      Set(records.map(\.id)).count == records.count
    else { throw FolderShortcutError.storage }
    for record in records { try record.requireAccount(account) }
    return records
  }

  func save(_ record: SavedFolderShortcut, account: CloudAccount) throws {
    try record.requireAccount(account)
    let existing = try all(account: account)
    let records = [record] + existing.filter { !$0.matchesFolder(record) }
    try write(records, accountID: account.id)
  }

  func remove(id: UUID, account: CloudAccount) throws -> [SavedFolderShortcut] {
    let records = try all(account: account)
    guard records.contains(where: { $0.id == id }) else { throw FolderShortcutError.unavailable }
    let remaining = records.filter { $0.id != id }
    if remaining.isEmpty {
      try remove(accountID: account.id)
    } else {
      try write(remaining, accountID: account.id)
    }
    return remaining
  }

  private func write(_ records: [SavedFolderShortcut], accountID: String) throws {
    let bytes = try JSONEncoder().encode(records)
    guard records.count <= Self.maximumRecords, bytes.count <= Self.maximumBytes else {
      throw FolderShortcutError.limitReached
    }
    var query = try query(accountID: accountID)
    let values: [CFString: Any] = [
      kSecValueData: bytes, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else {
      throw keychainFailure("SecItemUpdate", status: status)
    }
    query.merge(values) { _, value in value }
    let insertStatus = SecItemAdd(query as CFDictionary, nil)
    guard insertStatus == errSecSuccess else {
      throw keychainFailure("SecItemAdd", status: insertStatus)
    }
  }

  func remove(accountID: String) throws {
    let status = SecItemDelete(try query(accountID: accountID) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw keychainFailure("SecItemDelete", status: status)
    }
  }

  private func keychainFailure(_ operation: String, status: OSStatus) -> FolderShortcutError {
    #if DEBUG
      reportKeychainFailure?(operation, status)
    #endif
    return .storage
  }

  private func query(accountID: String) throws -> [CFString: Any] {
    guard UUID(uuidString: accountID) != nil else { throw FolderShortcutError.unavailable }
    return [
      kSecClass: kSecClassGenericPassword, kSecAttrService: "app.raiun.ios.folder-shortcut",
      kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
    ]
  }
}
