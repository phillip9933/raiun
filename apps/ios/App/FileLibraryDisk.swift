import Foundation
import RaiunCore

/// Called by the account-removal journal after all in-memory transfers are cancelled.
/// Replaying after a process restart is safe because no old transfer task survives.
enum FileLibraryDisk {
    static func root() throws -> URL {
        let url = try AccountStorage().directory().appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
        return url
    }

    static func removeAccount(_ accountID: String) throws {
        let root = try root()
        try OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true)).removeAccount(id: accountID)
        let history = root.appendingPathComponent("transfers.json")
        if FileManager.default.fileExists(atPath: history.path) {
            var entries = try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: history))
            entries.removeAll { $0.accountID == accountID }
            try JSONEncoder().encode(entries).write(to: history, options: [.atomic, .completeFileProtection])
        }
    }
}
