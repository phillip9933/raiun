import Foundation
import RaiunCore
import XCTest
@testable import Raiun

final class FileLibraryTests: XCTestCase {
    private let accountA = "11111111-1111-4111-8111-111111111111"
    private let accountB = "22222222-2222-4222-8222-222222222222"

    @MainActor
    func testRestoreAfterRemovalRecoveryCannotResurrectRemovedAccountHistory() throws {
        let root = try temporaryRoot()
        let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true))
        let savedA = record(accountID: accountA, itemID: "saved-a")
        _ = try commit(savedA, in: catalog)
        let entryA = entry(accountID: accountA, itemID: "transfer-a", status: .completed)
        let entryB = entry(accountID: accountB, itemID: "transfer-b", status: .failed, received: 2)
        try writeHistory([entryA, entryB], root: root)
        let library = FileLibrary(storageRoot: root)
        try library.restore(accounts: [account(accountA), account(accountB)])
        library.selectAccount(accountA)
        XCTAssertEqual(library.offline, [savedA])

        // Durable cleanup completed, but finalizing the account-removal journal failed.
        // The same FileLibrary still has A's old in-memory history when recovery retries.
        try writeHistory([entryB], root: root)
        try library.restore(accounts: [account(accountB)])

        XCTAssertEqual(library.transfers.map(\.id), [entryB.id])
        XCTAssertEqual(library.transfers.first?.accountID, accountB)
        XCTAssertEqual(library.transfers.first?.status, .failed)
        XCTAssertEqual(library.transfers.first?.received, 2)
        XCTAssertTrue(library.offline.isEmpty)
        XCTAssertThrowsError(try library.previewURL(savedA))
        let persisted = try readHistory(root: root)
        XCTAssertEqual(persisted.map(\.id), [entryB.id])
        XCTAssertFalse(persisted.contains { $0.accountID == accountA })
        XCTAssertEqual(persisted.first?.item, entryB.item)
    }

    @MainActor
    func testStartupMarksInterruptedAndCleansPendingFilesWithoutRemovingOfflineCopy() throws {
        let root = try temporaryRoot()
        let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true))
        let saved = record(accountID: accountA, itemID: "saved")
        let committed = try commit(saved, in: catalog)
        let interrupted = record(accountID: accountA, itemID: "interrupted")
        let pending = try catalog.stagingURL(for: interrupted)
        try Data("ab".utf8).write(to: pending)
        let partial = pending.deletingLastPathComponent()
            .appendingPathComponent(".raiun-download-\(UUID().uuidString).partial")
        try Data("abc".utf8).write(to: partial)
        let unrelated = root.appendingPathComponent("unrelated.txt")
        try Data("keep".utf8).write(to: unrelated)
        let downloading = entry(accountID: accountA, itemID: interrupted.item.id, status: .downloading,
                                received: 2, id: interrupted.id)
        let complete = entry(accountID: accountB, itemID: "complete", status: .completed)
        try writeHistory([downloading, complete], root: root)

        let library = FileLibrary(storageRoot: root)
        try library.restore(accounts: [account(accountA), account(accountB)])
        library.selectAccount(accountA)

        XCTAssertEqual(library.transfers.map(\.status), [.interrupted, .completed])
        XCTAssertEqual(try readHistory(root: root).map(\.status), [.interrupted, .completed])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: pending.deletingLastPathComponent().path).isEmpty)
        XCTAssertEqual(library.offline, [saved])
        XCTAssertEqual(try library.previewURL(saved), committed)
        XCTAssertEqual(try Data(contentsOf: committed), Data("data".utf8))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
    }

    @MainActor
    func testRepeatedRestorePreservesAdmittedHistoryOfflineFilesAndNewPendingWork() throws {
        let root = try temporaryRoot()
        let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true))
        let saved = record(accountID: accountA, itemID: "saved")
        let committed = try commit(saved, in: catalog)
        let first = entry(accountID: accountA, itemID: "first", status: .completed)
        let second = entry(accountID: accountB, itemID: "second", status: .cancelled, received: 1)
        try writeHistory([first, second], root: root)
        let library = FileLibrary(storageRoot: root)
        let accounts = [account(accountA), account(accountB)]
        try library.restore(accounts: accounts)
        library.selectAccount(accountA)

        // Only the first restore is startup recovery. A subsequent account reconciliation
        // must not discard a new pending destination belonging to the current process.
        let newWork = record(accountID: accountB, itemID: "new-work")
        let pending = try catalog.stagingURL(for: newWork)
        try Data("ne".utf8).write(to: pending)
        try library.restore(accounts: accounts)

        XCTAssertEqual(library.transfers.map(\.id), [first.id, second.id])
        XCTAssertEqual(library.transfers.map(\.status), [.completed, .cancelled])
        XCTAssertEqual(try readHistory(root: root).map(\.id), [first.id, second.id])
        XCTAssertEqual(library.offline, [saved])
        XCTAssertEqual(try Data(contentsOf: library.previewURL(saved)), Data("data".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: committed.path))
        XCTAssertEqual(try Data(contentsOf: pending), Data("ne".utf8))
    }

    @MainActor
    private func account(_ id: String) -> SavedAccount {
        SavedAccount(id: id, server: URL(string: "https://cloud.example.test")!,
                     username: "synthetic", displayName: "Synthetic account")
    }

    @MainActor
    private func record(accountID: String, itemID: String) -> OfflineRecord {
        OfflineRecord(accountID: accountID, item: item(itemID), spaceID: "personal",
                      savedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    @MainActor
    private func item(_ id: String) -> CloudItem {
        CloudItem(id: id, name: "\(id).txt", url: URL(string: "https://cloud.example.test/dav/spaces/personal/\(id).txt")!,
                  isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    }

    @MainActor
    private func entry(accountID: String, itemID: String, status: TransferEntry.Status,
                       received: Int64 = 4, id: String = UUID().uuidString) -> TransferEntry {
        let space = CloudSpace(id: "personal", name: "Personal",
                               davRoot: URL(string: "https://cloud.example.test/dav/spaces/personal")!, rootItemID: "root")
        return TransferEntry(id: id, accountID: accountID, item: item(itemID), space: space,
                             startedAt: Date(timeIntervalSince1970: 1_700_000_000), status: status, received: received)
    }

    @MainActor
    private func commit(_ record: OfflineRecord, in catalog: OfflineCatalog) throws -> URL {
        let pending = try catalog.stagingURL(for: record)
        try Data("data".utf8).write(to: pending)
        return try catalog.commit(record, downloadedFile: pending)
    }

    @MainActor
    private func writeHistory(_ entries: [TransferEntry], root: URL) throws {
        try JSONEncoder().encode(entries).write(to: root.appendingPathComponent("transfers.json"), options: .atomic)
    }

    @MainActor
    private func readHistory(root: URL) throws -> [TransferEntry] {
        try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: root.appendingPathComponent("transfers.json")))
    }

    @MainActor
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("raiun-file-library-tests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }
}
