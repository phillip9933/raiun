import Foundation
import RaiunCore
import Security

/// Each local account has independent, device-only Workflow folder choices.
@MainActor
struct WorkflowFolderStore {
  private static let maximumBytes = 16 * 1_024

  func read(_ role: WorkflowFolderBinding.Role, account: CloudAccount) throws
    -> WorkflowFolderBinding?
  {
    var request = try query(role, accountID: account.id)
    request[kSecReturnData] = true
    request[kSecMatchLimit] = kSecMatchLimitOne
    var value: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let bytes = value as? Data,
      (1...Self.maximumBytes).contains(bytes.count)
    else { throw WorkflowFolderError.unavailable }
    let record = try JSONDecoder().decode(WorkflowFolderBinding.self, from: bytes)
    try record.validate(for: account, role: role)
    return record
  }

  func write(_ record: WorkflowFolderBinding, account: CloudAccount) throws {
    try record.validate(for: account, role: record.role)
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= Self.maximumBytes else { throw WorkflowFolderError.unavailable }
    var request = try query(record.role, accountID: account.id)
    let values: [CFString: Any] = [
      kSecValueData: bytes, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemUpdate(request as CFDictionary, values as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw WorkflowFolderError.unavailable }
    request.merge(values) { _, value in value }
    guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else {
      throw WorkflowFolderError.unavailable
    }
  }

  private func remove(_ role: WorkflowFolderBinding.Role, accountID: String) throws {
    let status = SecItemDelete(try query(role, accountID: accountID) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw WorkflowFolderError.unavailable
    }
  }

  func removeAccount(_ accountID: String) throws {
    for role in WorkflowFolderBinding.Role.allCases { try remove(role, accountID: accountID) }
  }

  private func query(_ role: WorkflowFolderBinding.Role, accountID: String) throws
    -> [CFString: Any]
  {
    guard UUID(uuidString: accountID) != nil else { throw WorkflowFolderError.unavailable }
    return [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: "app.raiun.ios.workflow-folder.\(role.rawValue)",
      kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
    ]
  }
}
