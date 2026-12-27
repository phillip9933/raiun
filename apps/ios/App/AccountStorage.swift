import Foundation
import RaiunCore
import Security

struct SavedAccount: Codable, Identifiable, Hashable, Sendable {
  let id: String
  let server: URL
  let username: String
  var displayName: String
  var oauth: OAuthSessionBinding? = nil

  func requiredOAuthBinding() throws -> OAuthSessionBinding {
    guard let oauth, oauth.accountID.utf8.elementsEqual(id.utf8),
      oauth.server.absoluteString.utf8.elementsEqual(server.absoluteString.utf8)
    else { throw LocalStorageError.credentialUnavailable }
    return oauth
  }
}

enum LocalStorageError: Error {
  case unavailable
  case credentialUnavailable
}

struct AccountReadReceipt {
  let accounts: [SavedAccount]
  let completedRemovalIDs: [String]
  let preferredAccountID: String?
}

@MainActor
struct AccountStorage {
  private let service = "app.raiun.ios.accounts"
  private let oauthService = "app.raiun.ios.oauth"

  func read() throws -> [SavedAccount] {
    try journal.read()
  }

  /// Receipts escape only after the complete journal read/replay has committed successfully.
  func readWithRemovalReceipt() throws -> AccountReadReceipt {
    try Self.verifiedRead { completed in journal(completedRemoval: completed) }
  }

  private static func verifiedRead(
    _ makeJournal: (@escaping (String) -> Void) -> AccountRemovalStore<SavedAccount>
  ) throws -> AccountReadReceipt {
    var completed: [String] = []
    let saved = try makeJournal { completed.append($0) }.readSelection()
    return AccountReadReceipt(
      accounts: saved.accounts, completedRemovalIDs: completed,
      preferredAccountID: saved.preferredAccountID)
  }

  #if DEBUG
    // DEV-LIMIT(IOS-015): Synthetic receipt testing never uses platform credentials or files.
    static func testReadWithRemovalReceipt(
      load: @escaping () throws -> Data?, save: @escaping (Data) throws -> Void,
      delete: @escaping (String) throws -> Void
    ) throws -> AccountReadReceipt {
      try verifiedRead { completed in
        AccountRemovalStore(
          load: load, save: save,
          deleteCredential: {
            try delete($0)
            completed($0)
          })
      }
    }
  #endif

  func write(_ accounts: [SavedAccount], preferring accountID: String? = nil) throws {
    try journal.write(accounts, preferring: accountID)
  }

  func preferAccount(_ accountID: String) throws {
    try journal.preferAccount(accountID)
  }

  func remove(accountID: String) throws -> [SavedAccount] {
    try journal.remove(accountID: accountID)
  }

  private var journal: AccountRemovalStore<SavedAccount> {
    journal(completedRemoval: { _ in })
  }

  private func journal(completedRemoval: @escaping (String) -> Void)
    -> AccountRemovalStore<SavedAccount>
  {
    AccountRemovalStore(
      load: {
        let file = try directory().appendingPathComponent("accounts.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Data(contentsOf: file)
      },
      save: { data in
        let file = try directory().appendingPathComponent("accounts.json")
        try data.write(to: file, options: [.atomic, .completeFileProtection])
      },
      deleteCredential: { accountID in
        #if RAIUN_VAULT_LINKED
          try VaultSnapshotKeychain(accountID: accountID).remove()
          try VaultBiometricKeychain().forgetAccount(
            accountKey: VaultBiometricKeychain.accountKey(forLocalAccountID: accountID))
        #endif
        try removePassword(accountID: accountID)
        try removeOAuthArchive(accountID: accountID)
        try FileLibraryDisk.removeAccount(accountID)
        try accountAccentStorage().write(nil, for: accountID)
        let gallery = GalleryPreferences.url(directory: try directory(), accountID: accountID)
        try GalleryCatalogFile(preferences: gallery).remove()
        if FileManager.default.fileExists(atPath: gallery.path) {
          try FileManager.default.removeItem(at: gallery)
        }
        try FolderShortcutStore().remove(accountID: accountID)
        try WorkflowFolderStore().removeAccount(accountID)
        try projectSpaceCreationJournal().removeAccount(accountID: accountID)
        completedRemoval(accountID)
      }
    )
  }

  func accountAccentStorage() throws -> AccountAccentStorage {
    AccountAccentStorage(directory: try directory())
  }

  #if RAIUN_VAULT_LINKED
    func offlineVaultFileStore(account: SavedAccount) throws -> OfflineVaultFileStore {
      guard try journal.permitsCredentialAccess(accountID: account.id),
        try journal.read().contains(account)
      else { throw LocalStorageError.credentialUnavailable }
      return try OfflineVaultFileStore(library: FileLibraryDisk.root(), accountID: account.id)
    }
  #endif

  func savePassword(_ password: String, accountID: String) throws {
    guard try journal.permitsCredentialSave(accountID: accountID) else {
      throw LocalStorageError.credentialUnavailable
    }
    let query = keyQuery(accountID)
    let data = Data(password.utf8)
    let update = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
    if update == errSecSuccess { return }
    guard update == errSecItemNotFound else { throw LocalStorageError.unavailable }
    var insert = query
    insert[kSecValueData] = data
    insert[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else {
      throw LocalStorageError.unavailable
    }
  }

  func password(accountID: String) throws -> String {
    guard try journal.permitsCredentialAccess(accountID: accountID) else {
      throw LocalStorageError.credentialUnavailable
    }
    var query = keyQuery(accountID)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let data = result as? Data, let password = String(data: data, encoding: .utf8)
    else { throw LocalStorageError.credentialUnavailable }
    return password
  }

  func removePassword(accountID: String) throws {
    let result = SecItemDelete(keyQuery(accountID) as CFDictionary)
    guard result == errSecSuccess || result == errSecItemNotFound else {
      throw LocalStorageError.unavailable
    }
  }

  func insertOAuthArchive(_ archive: Data, account: SavedAccount) throws {
    _ = try account.requiredOAuthBinding()
    guard try journal.permitsCredentialSave(accountID: account.id)
    else { throw LocalStorageError.credentialUnavailable }
    var query = oauthQuery(account.id)
    query[kSecValueData] = archive
    query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    // Initial authorization must never replace a saved session.
    guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
      throw LocalStorageError.unavailable
    }
  }

  func oauthArchive(account: SavedAccount) throws -> Data {
    try requireSavedOAuthAccount(account)
    var query = oauthQuery(account.id)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let data = result as? Data
    else { throw LocalStorageError.credentialUnavailable }
    return data
  }

  func updateOAuthArchive(_ archive: Data, account: SavedAccount) throws {
    try requireSavedOAuthAccount(account)
    // Refresh cannot recreate a missing credential or a removed account.
    guard
      SecItemUpdate(
        oauthQuery(account.id) as CFDictionary,
        [kSecValueData: archive] as CFDictionary) == errSecSuccess
    else { throw LocalStorageError.unavailable }
  }

  func saveReauthorizedOAuthArchive(
    _ archive: Data, account: SavedAccount, verifiedProfile: AuthenticatedCurrentProfile
  ) throws {
    let binding = try account.requiredOAuthBinding()
    guard
      binding.matchesVerifiedIdentity(
        server: verifiedProfile.server, userID: verifiedProfile.userID)
    else { throw OAuthSessionError.identityNotVerified }
    try requireSavedOAuthAccount(account)
    let updated = SecItemUpdate(
      oauthQuery(account.id) as CFDictionary,
      [kSecValueData: archive] as CFDictionary)
    if updated == errSecItemNotFound {
      // Explicit reauthorization can recreate a missing item after proving the saved owner.
      try insertOAuthArchive(archive, account: account)
    } else if updated != errSecSuccess {
      throw LocalStorageError.unavailable
    }
  }

  func beginOAuthUse(account: SavedAccount) throws {
    // A crash or failed save after token rotation must not restore old tokens.
    // The empty value is deliberately not a valid session archive.
    try updateOAuthArchive(Data(), account: account)
  }

  func removeOAuthArchive(accountID: String) throws {
    let result = SecItemDelete(oauthQuery(accountID) as CFDictionary)
    guard result == errSecSuccess || result == errSecItemNotFound else {
      throw LocalStorageError.unavailable
    }
  }

  func requireSavedOAuthAccount(_ account: SavedAccount) throws {
    _ = try account.requiredOAuthBinding()
    guard try journal.permitsCredentialAccess(accountID: account.id),
      try journal.read().contains(account)
    else { throw LocalStorageError.credentialUnavailable }
  }

  private func oauthQuery(_ accountID: String) -> [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword, kSecAttrService: oauthService,
      kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
    ]
  }

  private func keyQuery(_ accountID: String) -> [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service,
      kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
    ]
  }

  func directory(createIfMissing: Bool = true) throws -> URL {
    guard
      let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first
    else { throw LocalStorageError.unavailable }
    var url = base.appendingPathComponent("Raiun", isDirectory: true)
    guard createIfMissing else { return url }
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
    return url
  }
}
