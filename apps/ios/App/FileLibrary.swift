import Combine
import Foundation
import RaiunCore

struct TransferEntry: Codable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable { case downloading, completed, failed, cancelled, interrupted }
    let id: String
    let accountID: String
    let item: CloudItem
    let space: CloudSpace
    let startedAt: Date
    var status: Status
    var received: Int64
}

/// Serializes catalog changes on the main actor. Credentials are never queued on disk.
@MainActor
final class FileLibrary: ObservableObject {
    @Published private(set) var transfers: [TransferEntry] = []
    @Published private(set) var offline: [OfflineRecord] = []
    @Published var message: String?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var admittedAccounts = Set<String>()
    private var activeAccountID: String?
    private var restored = false
    private let storageRoot: URL?

    init(storageRoot: URL? = nil) { self.storageRoot = storageRoot }

    private func root() throws -> URL {
        if let storageRoot { return storageRoot }
        return try FileLibraryDisk.root()
    }

    private func catalog() throws -> OfflineCatalog {
        OfflineCatalog(root: try root().appendingPathComponent("Offline", isDirectory: true))
    }

    func restore(accounts: [SavedAccount]) throws {
        admittedAccounts = Set(accounts.map(\.id))
        if restored {
            for entry in transfers where !admittedAccounts.contains(entry.accountID) { tasks[entry.id]?.cancel() }
            transfers.removeAll { !admittedAccounts.contains($0.accountID) }
            if let activeAccountID, !admittedAccounts.contains(activeAccountID) { selectAccount(nil) }
            try persistTransfers()
            return
        }
        let file = try root().appendingPathComponent("transfers.json")
        if FileManager.default.fileExists(atPath: file.path) {
            let saved = try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: file))
            guard Set(saved.map(\.id)).count == saved.count,
                  saved.allSatisfy({ UUID(uuidString: $0.id) != nil && UUID(uuidString: $0.accountID) != nil }) else {
                throw LocalStorageError.unavailable
            }
            transfers = saved.filter { admittedAccounts.contains($0.accountID) }.map { entry in
                var entry = entry
                if entry.status == .downloading { entry.status = .interrupted }
                return entry
            }
            try persistTransfers()
        }
        for account in accounts { try catalog().discardInterruptedDownloads(accountID: account.id) }
        restored = true
    }

    func selectAccount(_ accountID: String?) {
        activeAccountID = accountID
        offline = []
        guard let accountID, admittedAccounts.contains(accountID) else { return }
        do { offline = try catalog().read(accountID: accountID) }
        catch { message = "Saved files could not be opened. Unlock your device and try again." }
    }

    func admit(_ accountID: String) { admittedAccounts.insert(accountID) }

    func download(item: CloudItem, space: CloudSpace, account: SavedAccount, request: URLRequest) {
        guard admittedAccounts.contains(account.id), !item.isFolder,
              let length = item.size, let etag = item.etag else { return }
        guard !transfers.contains(where: { $0.accountID == account.id && $0.item.id == item.id && $0.space.id == space.id && $0.status == .downloading }) else {
            message = "This file is already downloading."
            return
        }
        let record = OfflineRecord(accountID: account.id, item: item, spaceID: space.id)
        let entry = TransferEntry(id: record.id, accountID: account.id, item: item, space: space,
                                  startedAt: Date(), status: .downloading, received: 0)
        do {
            let catalog = try catalog()
            let staging = try catalog.stagingURL(for: record)
            transfers.insert(entry, at: 0)
            do { try persistTransfers() }
            catch { transfers.removeAll { $0.id == entry.id }; throw error }
            tasks[entry.id] = Task {
                defer { tasks[entry.id] = nil }
                do {
                    _ = try await FileDownloader().download(request: request, expectedETag: etag,
                        expectedLength: length, destination: staging) { [weak self] received, _ in
                            await self?.updateProgress(id: entry.id, received: received)
                        }
                    try Task.checkCancellation()
                    guard admittedAccounts.contains(account.id) else { throw CancellationError() }
                    _ = try catalog.commit(record, downloadedFile: staging)
                    finish(id: entry.id, status: .completed)
                    if activeAccountID == account.id { selectAccount(account.id) }
                } catch {
                    // Only this transfer owns this staging destination.
                    if FileManager.default.fileExists(atPath: staging.path) {
                        do { try FileManager.default.removeItem(at: staging) }
                        catch { message = "A temporary download could not be removed. Unlock your device and retry account recovery." }
                    }
                    finish(id: entry.id, status: Task.isCancelled || error is CancellationError ? .cancelled : .failed)
                }
            }
        } catch { message = "The download could not be started. Check available storage and unlock your device." }
    }

    func cancel(_ id: String) { tasks[id]?.cancel() }

    func cancelAll(accountID: String) async {
        admittedAccounts.remove(accountID)
        let work = transfers.filter { $0.accountID == accountID }.compactMap { tasks[$0.id] }
        for task in work { task.cancel() }
        for task in work { await task.value }
        if activeAccountID == accountID { selectAccount(nil) }
    }

    func forgetRemovedAccount(_ accountID: String) {
        transfers.removeAll { $0.accountID == accountID }
    }

    func removeOffline(_ record: OfflineRecord) {
        guard record.accountID == activeAccountID, admittedAccounts.contains(record.accountID) else { return }
        do {
            try catalog().remove(record)
            selectAccount(record.accountID)
        } catch { message = "The saved file could not be removed. Unlock your device and try again." }
    }

    func previewURL(_ record: OfflineRecord) throws -> URL {
        guard record.accountID == activeAccountID, admittedAccounts.contains(record.accountID) else {
            throw LocalStorageError.unavailable
        }
        return try catalog().fileURL(for: record)
    }

    private func updateProgress(id: String, received: Int64) {
        guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].status == .downloading else { return }
        transfers[index].received = received
    }

    private func finish(id: String, status: TransferEntry.Status) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].status = status
        do { try persistTransfers() }
        catch { message = "Transfer history could not be saved. Check available storage and unlock your device." }
    }

    private func persistTransfers() throws {
        try JSONEncoder().encode(transfers).write(to: root().appendingPathComponent("transfers.json"),
                                                 options: [.atomic, .completeFileProtection])
    }
}
