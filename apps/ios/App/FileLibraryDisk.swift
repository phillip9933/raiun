import Foundation
import RaiunCore

/// Called by the account-removal journal after all in-memory transfers are cancelled.
/// Replaying after a process restart is safe because no old transfer task survives.
@MainActor
enum FileLibraryDisk {
  static func root() throws -> URL {
    let url = try AccountStorage().directory().appendingPathComponent("Library", isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete])
    return url
  }

  /// Each primitive batch is bounded. An unusually large cleanup can be resumed by recovery.
  static func cleanupUploads(accountID: String, root: URL) throws {
    let staging = try UploadStaging(root: root.appendingPathComponent("Uploads", isDirectory: true))
    for _ in 0..<128 {
      if !(try staging.cleanupOrphans(accountID: accountID)).more { return }
    }
    throw LocalStorageError.unavailable
  }

  static func cleanupPreviews(accountID: String, root: URL, removing: Bool = false) throws {
    let files = try PreviewFiles(root: root)
    for _ in 0..<128 {
      let result: PreviewCleanupResult
      if removing {
        result = try files.removeAccount(accountID: accountID)
      } else {
        result = try files.cleanupOrphans(accountID: accountID)
      }
      if !result.more { return }
    }
    throw LocalStorageError.unavailable
  }

  static func removeAccount(_ accountID: String) throws {
    let root = try root()
    // Live Favorites/Recents work has drained; startup recovery has no admitted tasks.
    // Repeat the durable tombstone before any other cleanup can fail.
    try FavoriteInventoryStore(root: root).removeAccount(accountID: accountID)
    try RecentFilesStore(root: root).removeAccount(accountID: accountID)
    #if RAIUN_VAULT_LINKED
      try OfflineVaultFileStore(library: root, accountID: accountID).removeAccount()
    #endif
    try TextDraftStore(library: root).removeAccount(accountID)
    try CompanionNoteSaveJournal(library: root).removeAccount(accountID)
    try FolderBackupProfileStore(library: root).removeAccount(accountID)
    try AutomaticBackupJournal(library: root, accountID: accountID).removeAccount()
    try cleanupPreviews(accountID: accountID, root: root, removing: true)
    try OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true))
      .removeAccount(id: accountID)
    try cleanupUploads(accountID: accountID, root: root)
    try UploadPickerCopies.shared.cleanup(accountID: accountID)
    let history = root.appendingPathComponent("transfers.json")
    if FileManager.default.fileExists(atPath: history.path) {
      var entries = try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: history))
      entries.removeAll { $0.accountID == accountID }
      try JSONEncoder().encode(entries).write(
        to: history, options: [.atomic, .completeFileProtection])
    }
  }
}
