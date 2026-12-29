import Darwin
import Foundation

public struct OfflineRecord: Codable, Identifiable, Hashable, Sendable {
  public let id: String
  public let accountID: String
  public let item: CloudItem
  public let spaceID: String
  public let savedAt: Date
  public let draftHandoffOrigin: NewTextDraftOrigin?

  public init(
    id: String = UUID().uuidString, accountID: String, item: CloudItem,
    spaceID: String, savedAt: Date = Date(), draftHandoffOrigin: NewTextDraftOrigin? = nil
  ) {
    self.id = id
    self.accountID = accountID
    self.item = item
    self.spaceID = spaceID
    self.savedAt = savedAt
    self.draftHandoffOrigin = draftHandoffOrigin
  }
}

public enum OfflineCatalogError: Error, Equatable {
  case invalidRecord, invalidPath, invalidCatalog, invalidFile, duplicateRecord
  case tooManyFolderPins, cleanupFailed, publicationUncertain
}

/// Private, account-scoped ordinary-file inventory. The caller serializes catalog
/// operations and cancels an account's downloads before removing that account.
public struct OfflineCatalog {
  public enum ExistingCopy: Sendable {
    case unrestricted
    case absent
    case exact(OfflineRecord)
  }

  public struct Inventory {
    public let files: [OfflineRecord]
    public let folderPins: [OfflineFolderPin]
    public let cleanupPending: Bool
  }

  private struct Snapshot: Codable {
    var version = 1
    var records: [OfflineRecord] = []
    var folderPins: [OfflineFolderPin]? = nil
    var pendingDeletionFiles: [String] = []
    var removingAccount = false
  }

  private let root: URL
  private let unresolvedRoot: URL
  private let persist: (Data, URL) throws -> Void
  private static let maximumFolderPins = 100

  public init(root: URL) {
    self.init(root: root, persist: Self.writeIndex)
  }

  init(root: URL, persist: @escaping (Data, URL) throws -> Void) {
    unresolvedRoot = root
    self.root =
      root.deletingLastPathComponent().resolvingSymlinksInPath()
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
      !snapshot.records.contains(where: { canonical($0.id) == canonical(record.id) })
    else {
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
    try readInventory(accountID: accountID).files
  }

  public func readFolderPins(accountID: String) throws -> [OfflineFolderPin] {
    try readInventory(accountID: accountID).folderPins
  }

  public func readInventory(accountID: String) throws -> (
    files: [OfflineRecord], folderPins: [OfflineFolderPin]
  ) {
    let account = try accountDirectory(accountID)
    let snapshot = try recover(account: account, accountID: accountID)
    return (snapshot.records, snapshot.folderPins ?? [])
  }

  /// Opens the published copies even if a retired copy still needs local cleanup.
  public func visibleInventory(accountID: String) throws -> Inventory {
    let account = try accountDirectory(accountID)
    return inventory(
      try recover(account: account, accountID: accountID, allowPendingDeletion: true))
  }

  /// Adds a local refresh locator after validating its account, ordinary DAV
  /// path and uniqueness. This does not contact or mutate the server.
  public func pinFolder(_ pin: OfflineFolderPin) throws {
    try pin.validate()
    let account = try accountDirectory(pin.accountID)
    var snapshot = try recover(account: account, accountID: pin.accountID)
    guard !snapshot.removingAccount else { throw OfflineCatalogError.invalidRecord }
    var pins = snapshot.folderPins ?? []
    let target = pin.targetKey
    let location = pin.locationKey
    guard
      !pins.contains(where: {
        $0.id == pin.id || $0.targetKey == target || $0.locationKey == location
      })
    else { throw OfflineCatalogError.duplicateRecord }
    guard pins.count < Self.maximumFolderPins else {
      throw OfflineCatalogError.tooManyFolderPins
    }
    pins.append(pin)
    snapshot.folderPins = pins
    try save(snapshot, account: account)
  }

  /// Removes only the exact persisted pin supplied by the caller. A stale row
  /// cannot remove a newer pin that happens to refer to the same folder.
  public func removeFolderPin(_ pin: OfflineFolderPin) throws {
    try pin.validate()
    let account = try accountDirectory(pin.accountID)
    var snapshot = try recover(account: account, accountID: pin.accountID)
    guard !snapshot.removingAccount else { throw OfflineCatalogError.invalidRecord }
    var pins = snapshot.folderPins ?? []
    guard pins.filter({ $0 == pin }).count == 1 else {
      throw OfflineCatalogError.invalidRecord
    }
    pins.removeAll { $0 == pin }
    snapshot.folderPins = pins.isEmpty ? nil : pins
    try save(snapshot, account: account)
  }

  public func fileURL(for record: OfflineRecord) throws -> URL {
    try validate(record)
    let account = try accountDirectory(record.accountID)
    let snapshot = try recover(
      account: account, accountID: record.accountID, allowPendingDeletion: true)
    guard snapshot.records.contains(record) else { throw OfflineCatalogError.invalidRecord }
    let file = storedURL(record, account: account)
    try validateFile(file, expectedSize: record.item.size)
    return file
  }

  /// Looks up already published copies without creating directories or replaying cleanup.
  /// A returned URL remains a candidate. Consumers must verify the opened descriptor.
  public func inspectionURLs(
    for records: [OfflineRecord], accountID: String
  ) throws -> [String: URL] {
    guard !records.isEmpty else { return [:] }
    guard UUID(uuidString: accountID) != nil, unresolvedRoot.isFileURL,
      unresolvedRoot.query == nil, unresolvedRoot.fragment == nil,
      root.path != "/", !root.lastPathComponent.isEmpty
    else { throw OfflineCatalogError.invalidPath }
    for record in records {
      try validate(record)
      guard record.accountID.utf8.elementsEqual(accountID.utf8) else {
        throw OfflineCatalogError.invalidRecord
      }
    }
    let account = root.appendingPathComponent(canonical(accountID), isDirectory: true)
    let files = account.appendingPathComponent("files", isDirectory: true)
    let parent = unresolvedRoot.deletingLastPathComponent()
    for directory in [parent.deletingLastPathComponent(), parent, root, account, files] {
      let type = try FileManager.default.attributesOfItem(atPath: directory.path)[.type]
      guard type as? FileAttributeType == .typeDirectory else {
        throw OfflineCatalogError.invalidPath
      }
    }
    let snapshot = try load(account: account, accountID: accountID, forInspection: true)
    guard !snapshot.removingAccount else { throw OfflineCatalogError.invalidRecord }
    let registered = Dictionary(
      uniqueKeysWithValues: snapshot.records.map { (canonical($0.id), $0) })
    var urls: [String: URL] = [:]
    for record in records {
      try Task.checkCancellation()
      guard let current = registered[canonical(record.id)], current == record,
        current.id.utf8.elementsEqual(record.id.utf8),
        current.accountID.utf8.elementsEqual(record.accountID.utf8),
        current.spaceID.utf8.elementsEqual(record.spaceID.utf8),
        current.item.id.utf8.elementsEqual(record.item.id.utf8),
        current.item.name.utf8.elementsEqual(record.item.name.utf8),
        current.item.etag.map({ Data($0.utf8) }) == record.item.etag.map({ Data($0.utf8) }),
        current.item.url.absoluteString.utf8.elementsEqual(record.item.url.absoluteString.utf8)
      else { continue }
      if let expected = record.draftHandoffOrigin,
        current.draftHandoffOrigin?.matchesLocation(expected) != true
      {
        continue
      }
      urls[record.id] = storedURL(record, account: account)
    }
    return urls
  }

  /// Reads a small account-scoped copy without recovering the catalog or repairing files.
  public func readSavedCopy(
    _ record: OfflineRecord, accountID: String, maximumBytes: Int, allowEmpty: Bool = false
  ) throws -> Data {
    guard maximumBytes > 0, maximumBytes < Int.max,
      let length = record.item.size, length >= (allowEmpty ? 0 : 1), length <= maximumBytes,
      let url = try inspectionURLs(for: [record], accountID: accountID)[record.id]
    else { throw OfflineCatalogError.invalidFile }
    let bytes = try Self.readPrivateFile(
      url, maximumBytes: maximumBytes, expectedSize: length, allowEmpty: allowEmpty)
    guard try inspectionURLs(for: [record], accountID: accountID)[record.id] == url else {
      throw OfflineCatalogError.invalidRecord
    }
    return bytes
  }

  /// A replacement uses a fresh UUID and leaves the old file and entry intact
  /// until the new file and atomic metadata replacement have both succeeded.
  public func commit(
    _ record: OfflineRecord, downloadedFile: URL, replacing expectedPrevious: OfflineRecord? = nil
  ) throws -> URL {
    try commit(
      record, downloadedFile: downloadedFile,
      expecting: expectedPrevious.map(ExistingCopy.exact) ?? .unrestricted)
  }

  public func commit(
    _ record: OfflineRecord, downloadedFile: URL, expecting previous: ExistingCopy
  ) throws -> URL {
    let (url, inventory) = try publishDownload(
      record, downloadedFile: downloadedFile, expecting: previous)
    guard !inventory.cleanupPending else { throw OfflineCatalogError.cleanupFailed }
    return url
  }

  /// Returns the committed inventory separately from whether retirement finished.
  public func publishDownload(
    _ record: OfflineRecord, downloadedFile: URL, expecting previous: ExistingCopy
  ) throws -> (url: URL, inventory: Inventory) {
    try validate(record)
    let account = try accountDirectory(record.accountID)
    var snapshot = try recover(account: account, accountID: record.accountID)
    let before = snapshot
    guard !snapshot.removingAccount,
      !snapshot.records.contains(where: { canonical($0.id) == canonical(record.id) })
    else {
      throw OfflineCatalogError.duplicateRecord
    }
    let replaced = snapshot.records.filter {
      $0.spaceID == record.spaceID && $0.item.id == record.item.id
    }
    guard replaced.count <= 1,
      replaced.allSatisfy({
        $0.accountID.utf8.elementsEqual(record.accountID.utf8)
          && $0.spaceID.utf8.elementsEqual(record.spaceID.utf8)
          && $0.item.id.utf8.elementsEqual(record.item.id.utf8)
      })
    else { throw OfflineCatalogError.invalidRecord }
    switch previous {
    case .unrestricted:
      break
    case .absent:
      guard replaced.isEmpty else { throw OfflineCatalogError.invalidRecord }
    case .exact(let expectedPrevious):
      guard replaced == [expectedPrevious], let existing = replaced.first,
        record.accountID.utf8.elementsEqual(expectedPrevious.accountID.utf8),
        record.spaceID.utf8.elementsEqual(expectedPrevious.spaceID.utf8),
        record.item.id.utf8.elementsEqual(expectedPrevious.item.id.utf8),
        record.item.url.absoluteString.utf8.elementsEqual(existing.item.url.absoluteString.utf8),
        record.item.url.absoluteString.utf8.elementsEqual(
          expectedPrevious.item.url.absoluteString.utf8)
      else { throw OfflineCatalogError.invalidRecord }
    }
    let pendingDirectory = account.appendingPathComponent("pending", isDirectory: true)
    try ensureDirectory(pendingDirectory)
    let expectedPending = pendingDirectory.appendingPathComponent(canonical(record.id) + ".pending")
    guard downloadedFile.isFileURL, downloadedFile.query == nil, downloadedFile.fragment == nil,
      downloadedFile.standardizedFileURL == expectedPending
    else {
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
    snapshot.records.removeAll { $0.spaceID == record.spaceID && $0.item.id == record.item.id }
    snapshot.records.append(record)
    snapshot.pendingDeletionFiles.append(contentsOf: replaced.map(fileName))
    do {
      try save(snapshot, account: account)
    } catch {
      // A write error may arrive after the atomic replacement. Only remove
      // the new file when the index can still be proven to be the old one.
      guard let disk = try? load(account: account, accountID: record.accountID),
        let actual = try? Self.comparisonBytes(disk)
      else { throw OfflineCatalogError.publicationUncertain }
      if actual == (try? Self.comparisonBytes(before)) {
        try unlink(destination)
        throw error
      }
      guard actual == (try? Self.comparisonBytes(snapshot)) else {
        throw OfflineCatalogError.publicationUncertain
      }
    }
    // The committed record remains authoritative if old-file deletion or
    // recording completion of that deletion must be retried.
    try? finishPendingDeletions(&snapshot, account: account)
    return (destination, inventory(snapshot))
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
    snapshot.folderPins = nil
    snapshot.pendingDeletionFiles = []
    try save(snapshot, account: account)
    _ = try recover(account: account, accountID: id)
  }

  private func inventory(_ snapshot: Snapshot) -> Inventory {
    Inventory(
      files: snapshot.records, folderPins: snapshot.folderPins ?? [],
      cleanupPending: !snapshot.pendingDeletionFiles.isEmpty)
  }

  private func finishPendingDeletions(_ snapshot: inout Snapshot, account: URL) throws {
    while let name = snapshot.pendingDeletionFiles.first {
      try unlink(account.appendingPathComponent("files").appendingPathComponent(name))
      var next = snapshot
      next.pendingDeletionFiles.removeFirst()
      try save(next, account: account)
      snapshot = next
    }
  }

  private func recover(
    account: URL, accountID: String, allowPendingDeletion: Bool = false
  ) throws -> Snapshot {
    var snapshot = try load(account: account, accountID: accountID)
    if snapshot.removingAccount {
      try removeOwnedFiles(in: account.appendingPathComponent("files"), pending: false)
      try removeOwnedFiles(in: account.appendingPathComponent("pending"), pending: true)
      // Keep the small account tombstone. A stale callback cannot recreate an entry.
      return snapshot
    }
    do {
      try finishPendingDeletions(&snapshot, account: account)
    } catch {
      guard allowPendingDeletion else { throw error }
    }
    let present = snapshot.records.filter {
      FileManager.default.fileExists(atPath: storedURL($0, account: account).path)
    }
    if present.count != snapshot.records.count {
      snapshot.records = present
      try save(snapshot, account: account)
    }
    for record in snapshot.records {
      try validateFile(storedURL(record, account: account), expectedSize: record.item.size)
    }
    // Recover only opaque, app-owned final files; active pending downloads are untouched.
    let registered = Set(snapshot.records.map(fileName)).union(snapshot.pendingDeletionFiles)
    try removeOwnedFiles(
      in: account.appendingPathComponent("files"), pending: false,
      keeping: registered, maximumRemovals: 128)
    return snapshot
  }

  private func load(account: URL, accountID: String, forInspection: Bool = false) throws -> Snapshot
  {
    let file = account.appendingPathComponent("catalog.json")
    var info = stat()
    if Darwin.lstat(file.path, &info) != 0 {
      guard errno == ENOENT else { throw OfflineCatalogError.invalidCatalog }
      return Snapshot()
    }
    let bytes: Data
    if forInspection {
      bytes = try Self.readInspectionIndex(file)
    } else {
      try validateFile(file, expectedSize: nil)
      bytes = try Data(contentsOf: file)
    }
    let snapshot = try JSONDecoder().decode(Snapshot.self, from: bytes)
    guard snapshot.version == 1,
      Set(snapshot.records.map { canonical($0.id) }).count == snapshot.records.count,
      (snapshot.folderPins?.count ?? 0) <= Self.maximumFolderPins,
      Set((snapshot.folderPins ?? []).map(\.id)).count == (snapshot.folderPins?.count ?? 0),
      Set(snapshot.pendingDeletionFiles).count == snapshot.pendingDeletionFiles.count,
      !(snapshot.removingAccount
        && (!snapshot.records.isEmpty || !(snapshot.folderPins ?? []).isEmpty))
    else {
      throw OfflineCatalogError.invalidCatalog
    }
    for record in snapshot.records {
      try validate(record)
      guard canonical(record.accountID) == canonical(accountID) else {
        throw OfflineCatalogError.invalidCatalog
      }
    }
    let pins = snapshot.folderPins ?? []
    for pin in pins {
      try pin.validate()
      guard
        OfflineFolderPin.canonicalUUID(pin.accountID)
          == OfflineFolderPin.canonicalUUID(accountID)
      else {
        throw OfflineCatalogError.invalidCatalog
      }
    }
    guard Set(pins.map(\.targetKey)).count == pins.count,
      Set(pins.map(\.locationKey)).count == pins.count
    else { throw OfflineCatalogError.invalidCatalog }
    let registered = Set(snapshot.records.map(fileName))
    guard
      snapshot.pendingDeletionFiles.allSatisfy({ validStoredName($0) && !registered.contains($0) })
    else {
      throw OfflineCatalogError.invalidCatalog
    }
    return snapshot
  }

  private static func readInspectionIndex(_ file: URL) throws -> Data {
    do {
      return try readPrivateFile(file, maximumBytes: 8 * 1_024 * 1_024)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw OfflineCatalogError.invalidCatalog
    }
  }

  private static func readPrivateFile(
    _ file: URL, maximumBytes: Int, expectedSize: Int64? = nil, allowEmpty: Bool = false
  ) throws -> Data {
    try Task.checkCancellation()
    // Normalize the system prefix without following links inside app storage.
    let canonical =
      file.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + file.path) : file
    let fd = canonical.withUnsafeFileSystemRepresentation { path in
      path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY) } ?? -1
    }
    guard fd >= 0 else { throw OfflineCatalogError.invalidFile }
    defer { _ = Darwin.close(fd) }
    var before = stat()
    guard Darwin.fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
      before.st_nlink == 1, before.st_size >= (allowEmpty ? 0 : 1), before.st_size <= maximumBytes,
      expectedSize.map({ $0 == before.st_size }) ?? true
    else { throw OfflineCatalogError.invalidFile }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let read = try handle.read(upToCount: Int(before.st_size) + 1)
    let bytes = read ?? Data()
    guard read != nil || allowEmpty, bytes.count == before.st_size
    else { throw OfflineCatalogError.invalidFile }
    if expectedSize != nil {
      // Copies must remain current throughout the read. The index can be
      // replaced atomically, so an open descriptor already gives a snapshot of it.
      var current = stat()
      guard Darwin.lstat(canonical.path, &current) == 0,
        current.st_dev == before.st_dev, current.st_ino == before.st_ino,
        current.st_nlink == 1, current.st_size == before.st_size,
        current.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
        current.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
        current.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
        current.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
      else { throw OfflineCatalogError.invalidFile }
    }
    try Task.checkCancellation()
    return bytes
  }

  private func save(_ snapshot: Snapshot, account: URL) throws {
    try persist(JSONEncoder().encode(snapshot), account.appendingPathComponent("catalog.json"))
  }

  private static func comparisonBytes(_ snapshot: Snapshot) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(snapshot)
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
      root.query == nil, root.fragment == nil, !root.lastPathComponent.isEmpty
    else {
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
      let type =
        try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
      guard type == .typeDirectory else { throw OfflineCatalogError.invalidPath }
    } else {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }
    #if os(iOS)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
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
      record.savedAt.timeIntervalSince1970.isFinite
    else {
      throw OfflineCatalogError.invalidRecord
    }
  }

  private func validateFile(_ file: URL, expectedSize: Int64?) throws {
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
      let size = attributes[.size] as? NSNumber,
      expectedSize == nil || size.int64Value == expectedSize
    else {
      throw OfflineCatalogError.invalidFile
    }
  }

  private func storedURL(_ record: OfflineRecord, account: URL) -> URL {
    account.appendingPathComponent("files").appendingPathComponent(fileName(record))
  }

  private func fileName(_ record: OfflineRecord) -> String {
    let candidate = (record.item.name as NSString).pathExtension.lowercased()
    let safe =
      !candidate.isEmpty && candidate.utf8.count <= 16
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

  private func removeOwnedFiles(
    in directory: URL, pending: Bool, keeping: Set<String> = [],
    maximumRemovals: Int = .max
  ) throws {
    try ensureDirectory(directory)
    var enumerationFailed = false
    guard
      let enumerator = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: nil,
        options: [.skipsSubdirectoryDescendants],
        errorHandler: { _, _ in
          enumerationFailed = true
          return false
        })
    else {
      throw OfflineCatalogError.cleanupFailed
    }
    var removed = 0
    for case let file as URL in enumerator {
      let name = file.lastPathComponent
      let partial =
        name.hasPrefix(".raiun-download-") && name.hasSuffix(".partial")
        && UUID(uuidString: String(name.dropFirst(16).dropLast(8))) != nil
      let own =
        pending
        ? (name.hasSuffix(".pending") && validStoredName(name)) || partial : validStoredName(name)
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
