import Darwin
import Foundation

public struct OfflineRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let accountID: String
    public let item: CloudItem
    public let spaceID: String
    public let savedAt: Date

    public init(id: String = UUID().uuidString, accountID: String, item: CloudItem,
                spaceID: String, savedAt: Date = Date()) {
        self.id = id
        self.accountID = accountID
        self.item = item
        self.spaceID = spaceID
        self.savedAt = savedAt
    }
}

public enum OfflineCatalogError: Error, Equatable {
    case invalidRecord, invalidPath, invalidCatalog, invalidFile, duplicateRecord, cleanupFailed
}

/// Private, account-scoped ordinary-file inventory. The caller serializes catalog
/// operations and cancels an account's downloads before removing that account.
public struct OfflineCatalog {
    private struct Snapshot: Codable {
        var version = 1
        var records: [OfflineRecord] = []
        var pendingDeletionFiles: [String] = []
        var removingAccount = false
    }

    private let root: URL
    private let persist: (Data, URL) throws -> Void

    public init(root: URL) {
        self.init(root: root, persist: Self.writeIndex)
    }

    init(root: URL, persist: @escaping (Data, URL) throws -> Void) {
        self.root = root.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
        self.persist = persist
    }

    /// Pass this private destination to FileDownloader. A pending file is not an
    /// offline entry until commit validates it and publishes the metadata.
    public func stagingURL(for record: OfflineRecord) throws -> URL {
        try validate(record)
        let account = try accountDirectory(record.accountID)
        let snapshot = try recover(account: account, accountID: record.accountID)
        guard !snapshot.removingAccount,
              !snapshot.records.contains(where: { canonical($0.id) == canonical(record.id) }) else {
            throw OfflineCatalogError.duplicateRecord
        }
        let directory = account.appendingPathComponent("pending", isDirectory: true)
        try ensureDirectory(directory)
        return directory.appendingPathComponent(canonical(record.id) + ".pending")
    }

    /// Call only during startup, before creating any download tasks. This removes
    /// process-interrupted staging files without changing committed offline entries.
    public func discardInterruptedDownloads(accountID: String) throws {
        let account = try accountDirectory(accountID)
        try removeOwnedFiles(in: account.appendingPathComponent("pending"), pending: true)
    }

    public func read(accountID: String) throws -> [OfflineRecord] {
        let account = try accountDirectory(accountID)
        return try recover(account: account, accountID: accountID).records
    }

    public func fileURL(for record: OfflineRecord) throws -> URL {
        try validate(record)
        let account = try accountDirectory(record.accountID)
        let snapshot = try recover(account: account, accountID: record.accountID)
        guard snapshot.records.contains(record) else { throw OfflineCatalogError.invalidRecord }
        let file = storedURL(record, account: account)
        try validateFile(file, expectedSize: record.item.size)
        return file
    }

    /// A replacement uses a fresh UUID and leaves the old file and entry intact
    /// until the new file and atomic metadata replacement have both succeeded.
    public func commit(_ record: OfflineRecord, downloadedFile: URL) throws -> URL {
        try validate(record)
        let account = try accountDirectory(record.accountID)
        var snapshot = try recover(account: account, accountID: record.accountID)
        guard !snapshot.removingAccount,
              !snapshot.records.contains(where: { canonical($0.id) == canonical(record.id) }) else {
            throw OfflineCatalogError.duplicateRecord
        }
        let pendingDirectory = account.appendingPathComponent("pending", isDirectory: true)
        try ensureDirectory(pendingDirectory)
        let expectedPending = pendingDirectory.appendingPathComponent(canonical(record.id) + ".pending")
        guard downloadedFile.isFileURL, downloadedFile.query == nil, downloadedFile.fragment == nil,
              downloadedFile.standardizedFileURL == expectedPending else {
            throw OfflineCatalogError.invalidPath
        }
        try validateFile(expectedPending, expectedSize: record.item.size)
        let destination = storedURL(record, account: account)
        // link refuses replacement and symlinks atomically; both files are on the private volume.
        guard Darwin.link(expectedPending.path, destination.path) == 0 else {
            throw errno == EEXIST ? OfflineCatalogError.duplicateRecord : OfflineCatalogError.invalidFile
        }
        guard Darwin.unlink(expectedPending.path) == 0 else {
            _ = Darwin.unlink(destination.path)
            throw OfflineCatalogError.cleanupFailed
        }
        let replaced = snapshot.records.filter { $0.spaceID == record.spaceID && $0.item.id == record.item.id }
        snapshot.records.removeAll { $0.spaceID == record.spaceID && $0.item.id == record.item.id }
        snapshot.records.append(record)
        snapshot.pendingDeletionFiles.append(contentsOf: replaced.map(fileName))
        do { try save(snapshot, account: account) }
        catch {
            guard Darwin.unlink(destination.path) == 0 || errno == ENOENT else {
                throw OfflineCatalogError.cleanupFailed
            }
            throw error
        }
        _ = try recover(account: account, accountID: record.accountID)
        return destination
    }

    public func remove(_ record: OfflineRecord) throws {
        try validate(record)
        let account = try accountDirectory(record.accountID)
        var snapshot = try recover(account: account, accountID: record.accountID)
        guard snapshot.records.contains(record) else { throw OfflineCatalogError.invalidRecord }
        snapshot.records.removeAll { canonical($0.id) == canonical(record.id) }
        snapshot.pendingDeletionFiles.append(fileName(record))
        try save(snapshot, account: account)
        _ = try recover(account: account, accountID: record.accountID)
    }

    public func removeAccount(id: String) throws {
        let account = try accountDirectory(id)
        // Explicit account deletion can recover even when its old index is corrupt.
        var snapshot = Snapshot()
        snapshot.removingAccount = true
        snapshot.records = []
        snapshot.pendingDeletionFiles = []
        try save(snapshot, account: account)
        _ = try recover(account: account, accountID: id)
    }

    private func recover(account: URL, accountID: String) throws -> Snapshot {
        var snapshot = try load(account: account, accountID: accountID)
        if snapshot.removingAccount {
            try removeOwnedFiles(in: account.appendingPathComponent("files"), pending: false)
            try removeOwnedFiles(in: account.appendingPathComponent("pending"), pending: true)
            // Keep the small account tombstone. A stale callback cannot recreate an entry.
            return snapshot
        }
        while let name = snapshot.pendingDeletionFiles.first {
            try unlink(account.appendingPathComponent("files").appendingPathComponent(name))
            snapshot.pendingDeletionFiles.removeFirst()
            try save(snapshot, account: account)
        }
        let present = snapshot.records.filter { FileManager.default.fileExists(atPath: storedURL($0, account: account).path) }
        if present.count != snapshot.records.count {
            snapshot.records = present
            try save(snapshot, account: account)
        }
        for record in snapshot.records {
            try validateFile(storedURL(record, account: account), expectedSize: record.item.size)
        }
        // Recover only opaque, app-owned final files; active pending downloads are untouched.
        let registered = Set(snapshot.records.map(fileName))
        try removeOwnedFiles(in: account.appendingPathComponent("files"), pending: false,
                             keeping: registered, maximumRemovals: 128)
        return snapshot
    }

    private func load(account: URL, accountID: String) throws -> Snapshot {
        let file = account.appendingPathComponent("catalog.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Snapshot() }
        try validateFile(file, expectedSize: nil)
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        guard snapshot.version == 1, Set(snapshot.records.map { canonical($0.id) }).count == snapshot.records.count,
              Set(snapshot.pendingDeletionFiles).count == snapshot.pendingDeletionFiles.count,
              !(snapshot.removingAccount && !snapshot.records.isEmpty) else {
            throw OfflineCatalogError.invalidCatalog
        }
        for record in snapshot.records {
            try validate(record)
            guard canonical(record.accountID) == canonical(accountID) else { throw OfflineCatalogError.invalidCatalog }
        }
        let registered = Set(snapshot.records.map(fileName))
        guard snapshot.pendingDeletionFiles.allSatisfy({ validStoredName($0) && !registered.contains($0) }) else {
            throw OfflineCatalogError.invalidCatalog
        }
        return snapshot
    }

    private func save(_ snapshot: Snapshot, account: URL) throws {
        try persist(JSONEncoder().encode(snapshot), account.appendingPathComponent("catalog.json"))
    }

    private static func writeIndex(_ data: Data, _ file: URL) throws {
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    private func accountDirectory(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil, root.isFileURL, root.path != "/",
              root.query == nil, root.fragment == nil, !root.lastPathComponent.isEmpty else {
            throw OfflineCatalogError.invalidPath
        }
        try ensureDirectory(root)
        let account = root.appendingPathComponent(canonical(id), isDirectory: true)
        try ensureDirectory(account)
        try ensureDirectory(account.appendingPathComponent("files", isDirectory: true))
        try ensureDirectory(account.appendingPathComponent("pending", isDirectory: true))
        return account
    }

    private func ensureDirectory(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let type = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard type == .typeDirectory else { throw OfflineCatalogError.invalidPath }
        } else {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
        if url == root {
            var protected = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try protected.setResourceValues(values)
        }
    }

    private func validate(_ record: OfflineRecord) throws {
        guard UUID(uuidString: record.id) != nil, UUID(uuidString: record.accountID) != nil,
              !record.spaceID.isEmpty, !record.item.id.isEmpty, !record.item.isFolder,
              !record.item.isEncryptedBoundary, let size = record.item.size, size >= 0,
              record.savedAt.timeIntervalSince1970.isFinite else {
            throw OfflineCatalogError.invalidRecord
        }
    }

    private func validateFile(_ file: URL, expectedSize: Int64?) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
              let size = attributes[.size] as? NSNumber,
              expectedSize == nil || size.int64Value == expectedSize else {
            throw OfflineCatalogError.invalidFile
        }
    }

    private func storedURL(_ record: OfflineRecord, account: URL) -> URL {
        account.appendingPathComponent("files").appendingPathComponent(fileName(record))
    }

    private func fileName(_ record: OfflineRecord) -> String {
        let candidate = (record.item.name as NSString).pathExtension.lowercased()
        let safe = !candidate.isEmpty && candidate.utf8.count <= 16
            && candidate.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        return canonical(record.id) + "." + (safe ? candidate : "data")
    }

    private func canonical(_ id: String) -> String { id.lowercased() }

    private func validStoredName(_ name: String) -> Bool {
        let pieces = name.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 2, UUID(uuidString: String(pieces[0])) != nil else { return false }
        return !pieces[1].isEmpty && pieces[1].utf8.count <= 16
            && pieces[1].utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
    }

    private func removeOwnedFiles(in directory: URL, pending: Bool, keeping: Set<String> = [],
                                  maximumRemovals: Int = .max) throws {
        try ensureDirectory(directory)
        var enumerationFailed = false
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                              options: [.skipsSubdirectoryDescendants],
                                                              errorHandler: { _, _ in enumerationFailed = true; return false }) else {
            throw OfflineCatalogError.cleanupFailed
        }
        var removed = 0
        for case let file as URL in enumerator {
            let name = file.lastPathComponent
            let partial = name.hasPrefix(".raiun-download-") && name.hasSuffix(".partial")
                && UUID(uuidString: String(name.dropFirst(16).dropLast(8))) != nil
            let own = pending ? (name.hasSuffix(".pending") && validStoredName(name)) || partial : validStoredName(name)
            guard own else { throw OfflineCatalogError.invalidPath }
            if !keeping.contains(name) {
                try unlink(file)
                removed += 1
                if removed >= maximumRemovals { break }
            }
        }
        if enumerationFailed { throw OfflineCatalogError.cleanupFailed }
    }

    private func unlink(_ file: URL) throws {
        guard Darwin.unlink(file.path) == 0 || errno == ENOENT else {
            throw OfflineCatalogError.cleanupFailed
        }
    }
}
