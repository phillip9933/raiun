#if RAIUN_VAULT_LINKED
  import CryptoKit
  import Darwin
  import Foundation
  import RaiunCore
  import Security

  /// Private storage for selected encrypted files. The caller must still check the live vault.
  @MainActor
  struct OfflineVaultFileStore {
    let library: URL
    let accountID: String
    private let fileManager = FileManager.default

    init(library: URL, accountID: String) {
      self.library = library
      self.accountID = accountID
    }

    func read(_ identity: EncryptedOfflineFileIdentity) throws -> EncryptedFileCiphertext? {
      guard let directory = try accountDirectory(create: false),
        let envelope = try readEnvelope(at: file(identity, in: directory))
      else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try EncryptedOfflineFileEnvelope.open(envelope, for: identity, using: key)
    }

    func hasCurrentCopy(_ identity: EncryptedOfflineFileIdentity) throws -> Bool {
      guard let directory = try accountDirectory(create: false),
        let envelope = try readEnvelope(at: file(identity, in: directory))
      else { return false }
      guard let key = try readKey() else { return false }
      do {
        _ = try EncryptedOfflineFileEnvelope.open(envelope, for: identity, using: key)
        return true
      } catch let error as EncryptedOfflineFileEnvelope.Error {
        switch error {
        case .authenticationFailed, .invalidCiphertext, .invalidEnvelope:
          return false
        }
      }
    }

    func save(
      _ ciphertext: EncryptedFileCiphertext, for identity: EncryptedOfflineFileIdentity
    ) throws {
      guard let directory = try accountDirectory(create: true) else {
        throw LocalStorageError.unavailable
      }
      let key = try readKey() ?? createKey()
      let envelope = try EncryptedOfflineFileEnvelope.seal(ciphertext, for: identity, using: key)
      let url = file(identity, in: directory)
      _ = try regularFileExists(at: url)
      try envelope.write(to: url, options: [.atomic, .completeFileProtection])
    }

    func remove(_ identity: EncryptedOfflineFileIdentity) throws -> Bool {
      guard let directory = try accountDirectory(create: false) else { return false }
      let url = file(identity, in: directory)
      guard try regularFileExists(at: url) else { return false }
      try fileManager.removeItem(at: url)
      return true
    }

    func removeAccount() throws {
      let status = SecItemDelete(try keyQuery() as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw LocalStorageError.unavailable
      }
      if let directory = try accountDirectory(create: false) {
        try fileManager.removeItem(at: directory)
      }
    }

    private func file(_ identity: EncryptedOfflineFileIdentity, in directory: URL) -> URL {
      directory.appendingPathComponent(identity.cacheName, isDirectory: false)
        .appendingPathExtension("sealed")
    }

    private func accountDirectory(create: Bool) throws -> URL? {
      try requireAccountID()
      let root = library.appendingPathComponent("Offline vault files", isDirectory: true)
      let digest = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }
        .joined()
      let directory = root.appendingPathComponent(digest, isDirectory: true)
      for url in [root, directory] {
        if try directoryExists(url) { continue }
        guard create else { return nil }
        try fileManager.createDirectory(
          at: url, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      }
      return directory
    }

    private func requireAccountID() throws {
      guard UUID(uuidString: accountID) != nil else { throw LocalStorageError.unavailable }
    }

    private func directoryExists(_ url: URL) throws -> Bool {
      var info = stat()
      let result = url.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.lstat($0, &info) } ?? -1
      }
      if result == -1 && errno == ENOENT { return false }
      guard result == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
        throw LocalStorageError.unavailable
      }
      return true
    }

    private func regularFileExists(at url: URL) throws -> Bool {
      var info = stat()
      let result = url.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.lstat($0, &info) } ?? -1
      }
      if result == -1 && errno == ENOENT { return false }
      guard result == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
        throw LocalStorageError.unavailable
      }
      return true
    }

    private func readEnvelope(at url: URL) throws -> Data? {
      // Use the canonical iOS data-root spelling before requiring no symlinks along the path.
      let pathURL = url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path) : url
      let descriptor = pathURL.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) } ?? -1
      }
      if descriptor == -1 && errno == ENOENT { return nil }
      guard descriptor >= 0 else { throw LocalStorageError.unavailable }
      let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      defer { try? file.close() }
      let limit = EncryptedOfflineFileEnvelope.maximumStoredBytes
      var info = stat()
      guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_nlink == 1, (1...Int64(limit)).contains(info.st_size)
      else { throw LocalStorageError.unavailable }
      var result = Data()
      while let chunk = try file.read(upToCount: limit + 1 - result.count), !chunk.isEmpty {
        result.append(chunk)
        guard result.count <= limit else { throw LocalStorageError.unavailable }
      }
      guard result.count == info.st_size else { throw LocalStorageError.unavailable }
      return result
    }

    private func keyQuery() throws -> [CFString: Any] {
      try requireAccountID()
      return [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "app.raiun.ios.vault-offline",
        kSecAttrAccount: accountID, kSecAttrSynchronizable: false,
      ]
    }

    private func readKey() throws -> SymmetricKey? {
      var query = try keyQuery()
      query[kSecMatchLimit] = kSecMatchLimitOne
      query[kSecReturnData] = true
      query[kSecReturnAttributes] = true
      var response: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &response)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let record = response as? [String: Any],
        record[kSecAttrAccessible as String] as? String
          == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
        var data = record[kSecValueData as String] as? Data, data.count == 32
      else { throw LocalStorageError.unavailable }
      defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
      return SymmetricKey(data: data)
    }

    private func createKey() throws -> SymmetricKey {
      let key = SymmetricKey(size: .bits256)
      var data = key.withUnsafeBytes { Data($0) }
      defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
      var query = try keyQuery()
      query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      query[kSecValueData] = data
      let status = SecItemAdd(query as CFDictionary, nil)
      if status == errSecDuplicateItem, let existing = try readKey() { return existing }
      guard status == errSecSuccess else { throw LocalStorageError.unavailable }
      return key
    }
  }
#endif
