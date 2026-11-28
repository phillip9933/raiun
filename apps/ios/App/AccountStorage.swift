import Foundation
import RaiunCore
import Security

struct SavedAccount: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let server: URL
    let username: String
    var displayName: String
}

enum LocalStorageError: Error {
    case unavailable
    case credentialUnavailable
}

struct AccountStorage {
    private let service = "app.raiun.ios.accounts"

    func read() throws -> [SavedAccount] {
        try journal.read()
    }

    func write(_ accounts: [SavedAccount]) throws {
        try journal.write(accounts)
    }

    func remove(accountID: String) throws -> [SavedAccount] {
        try journal.remove(accountID: accountID)
    }

    private var journal: AccountRemovalStore<SavedAccount> {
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
                try removePassword(accountID: accountID)
                try FileLibraryDisk.removeAccount(accountID)
            }
        )
    }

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

    private func keyQuery(_ accountID: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
         kSecAttrAccount: accountID, kSecAttrSynchronizable: false]
    }

    func directory() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { throw LocalStorageError.unavailable }
        var url = base.appendingPathComponent("Raiun", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return url
    }
}
