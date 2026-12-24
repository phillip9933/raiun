#if RAIUN_VAULT_LINKED
  import CryptoKit
  import Darwin
  import Foundation
  import RaiunCore
  import Security
  import Synchronization

  /// Private encrypted storage. Only an explicitly approved snapshot can open disconnected.
  @MainActor
  struct OfflineVaultFileStore {
    let library: URL
    let accountID: String
    private let fileManager = FileManager.default
    private static var snapshotCaptures: [URL: UUID] = [:]

    init(library: URL, accountID: String) {
      self.library = library
      self.accountID = accountID
    }

    func read(_ identity: EncryptedOfflineFileIdentity) throws -> EncryptedFileCiphertext? {
      guard let directory = try accountDirectory(create: false),
        let envelope = try readEnvelope(
          at: file(identity, in: directory),
          limit: EncryptedOfflineFileEnvelope.maximumMediaStoredBytes)
      else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try EncryptedOfflineFileEnvelope.open(envelope, for: identity, using: key)
    }

    func hasIndividualDownload(_ identity: EncryptedOfflineFileIdentity) throws -> Bool {
      guard let directory = try accountDirectory(create: false) else { return false }
      return try regularFileExists(at: file(identity, in: directory))
    }

    func hasCurrentCopy(_ identity: EncryptedOfflineFileIdentity) async throws -> Bool {
      guard let directory = try accountDirectory(create: false), let key = try readKey() else {
        return false
      }
      let url = file(identity, in: directory)
      let check = Task.detached(priority: .utility) {
        guard
          let envelope = try Self.readEnvelopeFile(
            at: url, limit: EncryptedOfflineFileEnvelope.maximumMediaStoredBytes, cancellable: true)
        else { return false }
        try Task.checkCancellation()
        do {
          _ = try EncryptedOfflineFileEnvelope.open(envelope, for: identity, using: key)
          try Task.checkCancellation()
          return true
        } catch is EncryptedOfflineFileEnvelope.Error {
          return false
        }
      }
      return try await withTaskCancellationHandler {
        try await check.value
      } onCancel: {
        check.cancel()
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

    func hasAnyDraft(for entry: EncryptedDirectoryEntry) throws -> Bool {
      guard let name = entry.draftCacheName else { throw LocalStorageError.unavailable }
      guard let directory = try accountDirectory(create: false) else { return false }
      return try [EncryptedVaultDraftEnvelope.Format.offline, .onlineText].contains { format in
        try regularFileExists(at: draftFile(name, in: directory, format: format))
      }
    }

    func hasDraft(
      _ identity: EncryptedDraftTarget, format: EncryptedVaultDraftEnvelope.Format = .offline
    ) throws -> Bool {
      guard let directory = try accountDirectory(create: false) else { return false }
      return try regularFileExists(at: draftFile(identity.cacheName, in: directory, format: format))
    }

    func draft(
      _ identity: EncryptedDraftTarget, format: EncryptedVaultDraftEnvelope.Format = .offline
    ) throws -> EncryptedVaultDraftEnvelope.Draft? {
      guard let directory = try accountDirectory(create: false),
        let envelope = try readEnvelope(
          at: draftFile(identity.cacheName, in: directory, format: format),
          limit: format.maximumStoredBytes)
      else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try EncryptedVaultDraftEnvelope.open(
        envelope, for: identity, using: key, format: format)
    }

    func saveDraft(
      _ content: EncryptedFileCiphertext, for identity: EncryptedDraftTarget,
      originalDigest: Data, replacing revision: UUID?,
      format: EncryptedVaultDraftEnvelope.Format = .offline
    ) throws -> EncryptedVaultDraftEnvelope.Draft {
      let previous = try draft(identity, format: format)
      guard previous?.id == revision else { throw EncryptedVaultDraftEnvelope.Error.changed }
      guard let directory = try accountDirectory(create: true) else {
        throw LocalStorageError.unavailable
      }
      let record = try EncryptedVaultDraftEnvelope.draft(
        content, for: identity, originalDigest: originalDigest, previous: previous, format: format)
      let key = try readKey() ?? createKey()
      let url = draftFile(identity.cacheName, in: directory, format: format)
      _ = try regularFileExists(at: url)
      try EncryptedVaultDraftEnvelope.seal(record, for: identity, using: key).write(
        to: url, options: [.atomic, .completeFileProtection])
      return record
    }

    func discardDraft(
      _ revision: UUID, for identity: EncryptedDraftTarget,
      format: EncryptedVaultDraftEnvelope.Format = .offline
    ) throws {
      guard let directory = try accountDirectory(create: false),
        try draft(identity, format: format)?.id == revision
      else { throw EncryptedVaultDraftEnvelope.Error.changed }
      try fileManager.removeItem(at: draftFile(identity.cacheName, in: directory, format: format))
    }

    private func draftFile(
      _ name: String, in directory: URL, format: EncryptedVaultDraftEnvelope.Format
    ) -> URL {
      directory.appendingPathComponent(name, isDirectory: false)
        .appendingPathExtension(format == .offline ? "draft" : "online-text-draft")
    }

    func cameraSetup() throws -> EncryptedCameraBackupPlan.Setup? {
      guard let directory = try accountDirectory(create: false),
        let bytes = try readEnvelope(
          at: directory.appendingPathComponent("camera.setup"),
          limit: EncryptedCameraBackupPlan.Setup.maximumStoredBytes)
      else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try EncryptedCameraBackupPlan.Setup(opening: bytes, accountID: accountID, using: key)
    }

    /// Compare and replace on the main actor so an old scene cannot reset newer consent.
    func replaceCameraSetup(
      _ expected: EncryptedCameraBackupPlan.Setup?, with next: EncryptedCameraBackupPlan.Setup?
    ) throws {
      guard try cameraSetup() == expected, next != expected,
        let directory = try accountDirectory(create: next != nil)
      else { throw EncryptedCameraBackupPlan.Failure.changedSelection }
      let url = directory.appendingPathComponent("camera.setup")
      guard try regularFileExists(at: url) == (expected != nil) else {
        throw EncryptedCameraBackupPlan.Failure.changedSelection
      }
      if let next {
        let key = try readKey() ?? createKey()
        try next.seal(accountID: accountID, using: key).write(
          to: url, options: [.atomic, .completeFileProtection])
      } else {
        try fileManager.removeItem(at: url)
      }
    }

    func hasCameraUpload(_ id: EncryptedCameraUploadID) throws -> Bool {
      guard let directory = try accountDirectory(create: false) else { return false }
      return try regularFileExists(at: directory.appendingPathComponent(id.storageName))
    }

    func cameraUpload(_ id: EncryptedCameraUploadID) throws -> EncryptedCameraUploadReceipt? {
      guard let directory = try accountDirectory(create: false),
        let bytes = try readEnvelope(
          at: directory.appendingPathComponent(id.storageName),
          limit: EncryptedCameraUploadID.maximumStoredBytes)
      else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try id.open(bytes, accountID: accountID, key: key)
    }

    /// Any existing marker, including an incomplete reservation, suppresses another PUT.
    func reserveCameraUpload(
      _ receipt: EncryptedCameraUploadReceipt, id: EncryptedCameraUploadID,
      createIfNeeded: Bool = false
    )
      throws
    {
      guard !receipt.verified, let directory = try accountDirectory(create: createIfNeeded),
        let key = try readKey() ?? (createIfNeeded ? createKey() : nil)
      else { throw LocalStorageError.unavailable }
      let url = directory.appendingPathComponent(id.storageName)
      guard try !regularFileExists(at: url) else { throw EncryptedCameraCreateError.reviewRequired }
      let bytes = try id.seal(receipt, accountID: accountID, key: key)
      try BackupReservation.create(bytes, at: url)
    }

    func verifyCameraUpload(_ receipt: EncryptedCameraUploadReceipt, id: EncryptedCameraUploadID)
      throws
    {
      guard let directory = try accountDirectory(create: false), let key = try readKey() else {
        throw LocalStorageError.unavailable
      }
      let url = directory.appendingPathComponent(id.storageName)
      guard !receipt.verified, try cameraUpload(id) == receipt else {
        throw EncryptedCameraCreateError.reviewRequired
      }
      let verified = EncryptedCameraUploadReceipt(nonce: receipt.nonce, verified: true)
      try id.seal(verified, accountID: accountID, key: key).write(
        to: url, options: [.atomic, .completeFileProtection])
    }

    func snapshot(in scope: EncryptedFolderSnapshot.Scope) throws -> EncryptedFolderSnapshot? {
      guard scope.belongs(to: accountID) else { throw LocalStorageError.unavailable }
      guard let directory = try accountDirectory(create: false),
        let bytes = try readEnvelope(
          at: snapshotFile(scope, in: directory),
          limit: EncryptedFolderSnapshot.maximumStoredBytes)
      else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try EncryptedFolderSnapshot.open(
        bytes, in: scope, using: key,
        readMember: SnapshotMembers.reader(in: directory, scope: scope))
    }

    private var approvals: VaultSnapshotKeychain { VaultSnapshotKeychain(accountID: accountID) }

    private func readApproval() throws -> EncryptedFolderSnapshot.OfflineApproval? {
      try requireAccountID()
      guard let bytes = try approvals.read() else { return nil }
      guard let key = try readKey() else { throw LocalStorageError.unavailable }
      return try EncryptedFolderSnapshot.OfflineApproval(
        opening: bytes, accountID: accountID, using: key)
    }

    /// Metadata only. Keep removal possible even if the approved file was lost.
    func offlineApproval(for account: CloudAccount) throws -> EncryptedFolderSnapshot
      .OfflineApproval?
    {
      guard account.id.utf8.elementsEqual(accountID.utf8) else {
        throw LocalStorageError.unavailable
      }
      let approval = try readApproval()
      try approval?.requireAccount(account)
      return approval
    }

    /// The caller supplies a freshly verified root and proof from the unlocked online session.
    func enableOfflineSnapshot(
      _ snapshot: EncryptedFolderSnapshot, root: EncryptedDirectory, proof: Data,
      account: CloudAccount
    ) throws -> EncryptedFolderSnapshot.OfflineApproval {
      try Task.checkCancellation()
      guard try offlineApproval(for: account) == nil,
        let current = try self.snapshot(in: snapshot.scope), let key = try readKey()
      else { throw EncryptedFolderSnapshot.Failure.changed }
      let approval = try EncryptedFolderSnapshot.OfflineApproval(
        snapshot: snapshot, root: root, proof: proof, account: account)
      try approval.requireSnapshot(current)
      let bytes = try approval.seal(using: key)
      try Task.checkCancellation()
      try approvals.insert(bytes)
      return approval
    }

    func openOfflineSnapshot(
      _ approval: EncryptedFolderSnapshot.OfflineApproval, account: CloudAccount
    ) throws -> EncryptedFolderSnapshot {
      try Task.checkCancellation()
      guard try offlineApproval(for: account) == approval,
        let saved = try snapshot(in: approval.scope)
      else { throw EncryptedFolderSnapshot.Failure.changed }
      try approval.requireSnapshot(saved)
      try Task.checkCancellation()
      return saved
    }

    func disableOfflineSnapshot(
      _ approval: EncryptedFolderSnapshot.OfflineApproval, account: CloudAccount
    ) throws {
      guard try offlineApproval(for: account) == approval else {
        throw EncryptedFolderSnapshot.Failure.changed
      }
      try approvals.remove()
    }

    /// Keep the previous generation until every new member has been verified.
    /// A stale confirmation cannot remove or replace another generation.
    func replaceSnapshot(
      in scope: EncryptedFolderSnapshot.Scope, expected: UUID?, with next: EncryptedFolderSnapshot?,
      staged: SnapshotMembers?
    ) throws {
      guard next?.scope == nil || next?.scope == scope,
        next?.generation == staged?.generation,
        next?.generation != expected, try snapshot(in: scope)?.generation == expected,
        let directory = try accountDirectory(create: next != nil)
      else { throw EncryptedFolderSnapshot.Failure.changed }
      if let staged, let next {
        guard
          staged.stage
            == SnapshotMembers.directory(
              in: directory, scope: scope, generation: next.generation),
          Self.snapshotCaptures[staged.guardURL] == next.generation,
          try directoryExists(staged.stage)
        else { throw EncryptedFolderSnapshot.Failure.changed }
      }
      let url = snapshotFile(scope, in: directory)
      guard try regularFileExists(at: url) == (expected != nil) else {
        throw EncryptedFolderSnapshot.Failure.changed
      }
      let approval = try readApproval()
      let sealed: Data?
      if let next {
        let key = try readKey() ?? createKey()
        sealed = try next.seal(using: key)
      } else {
        sealed = nil
      }
      try Task.checkCancellation()
      // Revoke first. If publication fails, the previous snapshot stays online-only.
      // Removing the anchor also prevents an old disk generation from reopening later.
      if approval?.scope == scope { try approvals.remove() }
      if let sealed {
        try sealed.write(to: url, options: [.atomic, .completeFileProtection])
      } else {
        try fileManager.removeItem(at: url)
      }
      // The authenticated manifest is the only publication pointer. Old members
      // are now unreachable, including when deferred cleanup fails.
      if let expected {
        let previous = SnapshotMembers.directory(in: directory, scope: scope, generation: expected)
        if (try? directoryExists(previous)) == true { try? fileManager.removeItem(at: previous) }
      }
    }

    private func snapshotFile(_ scope: EncryptedFolderSnapshot.Scope, in directory: URL) -> URL {
      directory.appendingPathComponent(scope.cacheName).appendingPathExtension("snapshot")
    }

    /// Opaque legacy filenames cannot prove which vault a saved item belongs to.
    /// An absent or empty account directory and no offline approval are required.
    func requireNoRootRenameDependents() throws {
      guard try readApproval() == nil else { throw EncryptedFolderRootRenameError.unavailable }
      guard let directory = try accountDirectory(create: false) else { return }
      let failed = Mutex(false)
      guard
        let items = fileManager.enumerator(
          at: directory, includingPropertiesForKeys: [], options: [.skipsSubdirectoryDescendants],
          errorHandler: { _, _ in
            failed.withLock { $0 = true }
            return false
          }),
        items.nextObject() == nil, !failed.withLock({ $0 })
      else { throw EncryptedFolderRootRenameError.unavailable }
    }

    func removeAccount() throws {
      try approvals.remove()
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

    private func readEnvelope(
      at url: URL, limit: Int = EncryptedOfflineFileEnvelope.maximumStoredBytes
    ) throws -> Data? {
      try Self.readEnvelopeFile(at: url, limit: limit)
    }

    private nonisolated static func readEnvelopeFile(
      at url: URL, limit: Int, cancellable: Bool = false
    ) throws -> Data? {
      // Use the canonical iOS data-root spelling before requiring no symlinks along the path.
      let pathURL = url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path) : url
      let descriptor = pathURL.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) } ?? -1
      }
      if descriptor == -1 && errno == ENOENT { return nil }
      guard descriptor >= 0 else { throw LocalStorageError.unavailable }
      let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      defer { try? file.close() }
      var info = stat()
      guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_nlink == 1, (1...Int64(limit)).contains(info.st_size)
      else { throw LocalStorageError.unavailable }
      var result = Data()
      result.reserveCapacity(Int(info.st_size))
      while let chunk = try file.read(upToCount: min(64 * 1_024, limit + 1 - result.count)),
        !chunk.isEmpty
      {
        if cancellable { try Task.checkCancellation() }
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

  extension OfflineVaultFileStore {
    /// Stage one generation in its final private directory before replacing the
    /// manifest. Only one capture for a given vault can stage in this process.
    func beginSnapshotMembers(
      in scope: EncryptedFolderSnapshot.Scope, expected: UUID?
    ) throws -> SnapshotMembers {
      guard scope.belongs(to: accountID), try snapshot(in: scope)?.generation == expected,
        let directory = try accountDirectory(create: true)
      else { throw EncryptedFolderSnapshot.Failure.changed }
      let prefix = SnapshotMembers.prefix(scope)
      let guardURL = directory.appendingPathComponent(prefix)
      guard Self.snapshotCaptures[guardURL] == nil else {
        throw EncryptedFolderSnapshot.Failure.changed
      }
      let id = UUID()
      Self.snapshotCaptures[guardURL] = id
      do {
        // Collect only abandoned generations from this vault. The manifest and
        // the current stage remain independent of this best-effort cleanup.
        let children = try fileManager.contentsOfDirectory(atPath: directory.path)
        for name in children where name.hasPrefix(prefix) {
          guard let id = UUID(uuidString: String(name.dropFirst(prefix.count))), id != expected
          else { continue }
          let candidate = directory.appendingPathComponent(name, isDirectory: true)
          if (try? directoryExists(candidate)) == true {
            try? fileManager.removeItem(at: candidate)
          }
        }
        let stage = SnapshotMembers.directory(in: directory, scope: scope, generation: id)
        try fileManager.createDirectory(
          at: stage, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        return SnapshotMembers(
          generation: id, stage: stage, guardURL: guardURL,
          read: SnapshotMembers.reader(in: directory, scope: scope))
      } catch {
        Self.snapshotCaptures[guardURL] = nil
        throw error
      }
    }

    func finishSnapshotMembers(
      _ staged: SnapshotMembers, in scope: EncryptedFolderSnapshot.Scope, published: Bool
    ) {
      guard Self.snapshotCaptures[staged.guardURL] == staged.generation else { return }
      defer { Self.snapshotCaptures[staged.guardURL] = nil }
      if published { return }
      do {
        guard try snapshot(in: scope)?.generation != staged.generation else { return }
        if try directoryExists(staged.stage) { try fileManager.removeItem(at: staged.stage) }
      } catch {
        // The next capture can collect it once the manifest is readable again.
      }
    }

    @MainActor
    struct SnapshotMembers {
      let generation: UUID
      fileprivate let stage: URL
      fileprivate let guardURL: URL
      let read: EncryptedFolderSnapshot.ReadMember

      func write(_ revision: String, bytes: Data) throws {
        guard OfflineVaultFileStore.snapshotCaptures[guardURL] == generation else {
          throw EncryptedFolderSnapshot.Failure.changed
        }
        let url = try Self.member(revision, in: stage)
        try BackupReservation.create(bytes, at: url)
      }

      fileprivate nonisolated static func prefix(_ scope: EncryptedFolderSnapshot.Scope) -> String {
        scope.cacheName + ".snapshot-members-"
      }

      fileprivate nonisolated static func directory(
        in directory: URL, scope: EncryptedFolderSnapshot.Scope, generation: UUID
      ) -> URL {
        directory.appendingPathComponent(prefix(scope) + generation.uuidString, isDirectory: true)
      }

      fileprivate nonisolated static func reader(
        in parent: URL, scope: EncryptedFolderSnapshot.Scope
      ) -> EncryptedFolderSnapshot.ReadMember {
        { generation, revision, length in
          let path = directory(in: parent, scope: scope, generation: generation)
          let url = try member(revision, in: path)
          guard
            let bytes = try OfflineVaultFileStore.readEnvelopeFile(
              at: url, limit: length, cancellable: true)
          else { throw EncryptedFolderSnapshot.Failure.changed }
          return bytes
        }
      }

      private nonisolated static func member(_ revision: String, in directory: URL) throws -> URL {
        guard revision.utf8.count == 64,
          revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw EncryptedFolderSnapshot.Failure.invalid }
        return directory.appendingPathComponent(revision, isDirectory: false)
      }
    }
  }

  extension OfflineVaultFileStore {
    /// The marker is only an index. Keep the authenticated reservation even
    /// if marking, verifying or removing the marker fails.
    private func pendingDirectory(create: Bool) throws -> URL? {
      guard let account = try accountDirectory(create: false) else { return nil }
      let directory = account.appendingPathComponent("Pending camera checks", isDirectory: true)
      if try directoryExists(directory) { return directory }
      guard create else { return nil }
      try fileManager.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      return directory
    }

    func ensureUploadIndexed(_ receipt: EncryptedCameraUploadReceipt, id: EncryptedCameraUploadID)
      throws
    {
      guard receipt.canRecover, try cameraUpload(id) == receipt,
        let directory = try pendingDirectory(create: true)
      else { throw LocalStorageError.unavailable }
      let marker = directory.appendingPathComponent(id.pendingKey)
      if try !regularFileExists(at: marker) { try BackupReservation.create(Data([1]), at: marker) }
    }

    func confirmIndexedCameraUpload(
      _ receipt: EncryptedCameraUploadReceipt, id: EncryptedCameraUploadID
    ) throws {
      try verifyCameraUpload(receipt, id: id)
      if let directory = try pendingDirectory(create: false) {
        let file = directory.appendingPathComponent(id.pendingKey)
        if try regularFileExists(at: file) { try fileManager.removeItem(at: file) }
      }
    }

    func pendingCameraUploads(
      in folder: EncryptedDirectory, current: @MainActor () throws -> Void
    ) async throws -> VaultCameraRecovery.Listing {
      try current()
      var listing = VaultCameraRecovery.Listing()
      guard let directory = try pendingDirectory(create: false) else { return listing }
      let failed = Mutex(false)
      guard
        let files = fileManager.enumerator(
          at: directory, includingPropertiesForKeys: [], options: [.skipsSubdirectoryDescendants],
          errorHandler: { _, _ in
            failed.withLock { $0 = true }
            return false
          })
      else { throw LocalStorageError.unavailable }
      var visited = 0
      while let file = files.nextObject() as? URL {
        visited += 1
        if visited.isMultiple(of: 16) { await Task.yield() }
        try current()
        guard visited <= 20_000 else {
          listing.incomplete = true
          break
        }
        // A damaged receipt must remain reserved. It must not hide the other
        // authenticated records or a separate, unsent package.
        guard (try? regularFileExists(at: file)) == true,
          let key = EncryptedCameraUploadID(pendingKey: file.lastPathComponent),
          let receipt = try? cameraUpload(key)
        else {
          listing.incomplete = true
          continue
        }
        if let pending = receipt.pendingOriginal(in: folder) {
          listing.items.append(
            VaultCameraRecovery(
              key: key, receipt: receipt, encodedName: pending.encodedName, size: pending.size))
        }
      }
      try current()
      if failed.withLock({ $0 }) { listing.incomplete = true }
      return listing
    }
  }
  extension OfflineVaultFileStore {
    /// One ready-to-send file per folder. Only a complete, sealed package is
    /// discoverable. Work in the protected temporary directory until then.
    func keepPreparedImport(
      _ receipt: EncryptedCameraUploadReceipt, package: URL, slot: EncryptedCameraUploadID
    ) throws {
      guard receipt.canRecover, let directory = try accountDirectory(create: true),
        try directoryExists(package),
        try regularFileExists(at: package.appendingPathComponent("content")),
        try !hasCameraUpload(.submittedImport(receipt.nonce))
      else { throw LocalStorageError.unavailable }
      let key = try readKey() ?? createKey()
      let sealed = try slot.seal(receipt, accountID: accountID, key: key)
      try BackupReservation.create(sealed, at: package.appendingPathComponent("receipt"))
      let target = directory.appendingPathComponent(
        "prepared-" + slot.pendingKey, isDirectory: true)
      try fileManager.moveItem(at: package, to: target)
    }

    func preparedImport(_ slot: EncryptedCameraUploadID) throws -> VaultPreparedImport? {
      guard let directory = try accountDirectory(create: false) else { return nil }
      let package = directory.appendingPathComponent(
        "prepared-" + slot.pendingKey, isDirectory: true)
      guard try directoryExists(package) else { return nil }
      let file = package.appendingPathComponent("content")
      guard try regularFileExists(at: file), let key = try readKey(),
        let data = try readEnvelope(
          at: package.appendingPathComponent("receipt"),
          limit: EncryptedCameraUploadID.maximumStoredBytes)
      else { throw LocalStorageError.unavailable }
      let receipt = try slot.open(data, accountID: accountID, key: key)
      guard receipt.canRecover else { throw LocalStorageError.unavailable }
      return VaultPreparedImport(slot: slot, receipt: receipt, file: file)
    }

    func removePreparedImport(_ item: VaultPreparedImport) throws {
      guard let current = try preparedImport(item.slot), current.receipt == item.receipt else {
        throw LocalStorageError.unavailable
      }
      try fileManager.removeItem(at: current.file.deletingLastPathComponent())
    }
  }
  extension OfflineVaultFileStore {
    func vaultDownloadDirectory() throws -> URL {
      guard let account = try accountDirectory(create: true) else {
        throw LocalStorageError.unavailable
      }
      let target = account.appendingPathComponent("Encrypted transfers", isDirectory: true)
      if try !directoryExists(target) {
        try fileManager.createDirectory(
          at: target, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      }
      return target
    }
  }
#endif
