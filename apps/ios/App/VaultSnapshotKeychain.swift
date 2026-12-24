#if RAIUN_VAULT_LINKED
  import Foundation
  import LocalAuthentication
  import RaiunCore
  import Security

  /// One sealed approval per sign-in. No update operation can silently replace an approval.
  @MainActor
  struct VaultSnapshotKeychain {
    let accountID: String

    private func query() throws -> [CFString: Any] {
      guard UUID(uuidString: accountID) != nil else { throw LocalStorageError.unavailable }
      return [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "app.raiun.ios.vault-snapshot-approval.v1",
        kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
      ]
    }

    func read() throws -> Data? {
      var request = try query()
      let context = LAContext()
      context.interactionNotAllowed = true
      defer { context.invalidate() }
      request[kSecUseAuthenticationContext] = context
      request[kSecMatchLimit] = kSecMatchLimitOne
      request[kSecReturnData] = true
      request[kSecReturnAttributes] = true
      var response: CFTypeRef?
      let status = SecItemCopyMatching(request as CFDictionary, &response)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let item = response as? [String: Any],
        item[kSecAttrAccessible as String] as? String
          == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
        let bytes = item[kSecValueData as String] as? Data,
        (1...EncryptedFolderSnapshot.OfflineApproval.maximumStoredBytes).contains(bytes.count)
      else { throw LocalStorageError.unavailable }
      return bytes
    }

    func insert(_ value: Data) throws {
      guard (1...EncryptedFolderSnapshot.OfflineApproval.maximumStoredBytes).contains(value.count)
      else { throw LocalStorageError.unavailable }
      var request = try query()
      request[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      request[kSecValueData] = value
      let status = SecItemAdd(request as CFDictionary, nil)
      if status == errSecDuplicateItem { throw EncryptedFolderSnapshot.Failure.changed }
      guard status == errSecSuccess else { throw LocalStorageError.unavailable }
    }

    func remove() throws {
      let status = SecItemDelete(try query() as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw LocalStorageError.unavailable
      }
    }
  }
#endif
