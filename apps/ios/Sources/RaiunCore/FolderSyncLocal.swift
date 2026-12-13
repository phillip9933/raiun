import CryptoKit
import Darwin
import Foundation

public enum FolderSyncLocalError: Error, Equatable, Sendable, LocalizedError {
  case invalidName, inventoryLimit, incompleteInventory, sourceChanged, occupied, storage
  case cleanupRequired, publicationUncertain

  public var errorDescription: String? {
    switch self {
    case .invalidName: "This filename cannot be used for two-way sync."
    case .inventoryLimit: "This device folder has too many items to compare."
    case .incompleteInventory: "Raiun could not compare the whole device folder."
    case .sourceChanged: "The device file changed. Compare the folders again."
    case .occupied: "A file or folder already uses this name on the device."
    case .storage: "Raiun could not write to the selected device folder."
    case .cleanupRequired: "Check the device folder for an incomplete download."
    case .publicationUncertain: "Check the device folder before trying this download again."
    }
  }
}

extension FolderBackupSource {
  /// Run the coordinated Files operations off the main actor.
  public func syncInventory(
    account: CloudAccount, expectedLineage: [Data],
    requireCurrent: @escaping @Sendable () throws -> Void = {}
  ) throws -> FolderSyncReview.Inventory<FolderSyncDecision.Local> {
    try requireCurrent()
    return try withResolvedDirectory(account: account) { root in
      try Self.coordinatedRead(root, failure: .incompleteInventory) { coordinated in
        try FolderSyncLocal.requireSameURL(root, coordinated)
        return try FolderSyncLocal.inventory(
          at: coordinated, expectedLineage: expectedLineage, requireCurrent: requireCurrent)
      }
    }
  }

  public func syncRead(
    name: String, expected: FolderSyncDecision.Local, account: CloudAccount,
    expectedLineage: [Data],
    requireCurrent: @escaping @Sendable () throws -> Void = {}
  ) throws -> Data {
    try requireCurrent()
    return try withResolvedDirectory(account: account) { root in
      try Self.coordinatedRead(root, failure: .sourceChanged) { coordinated in
        try FolderSyncLocal.requireSameURL(root, coordinated)
        return try FolderSyncLocal.read(
          name: name, expected: expected, at: coordinated, expectedLineage: expectedLineage,
          requireCurrent: requireCurrent)
      }
    }
  }

  public func syncCreate(
    name: String, bytes: Data, account: CloudAccount, expectedLineage: [Data],
    preserving original: (name: String, version: FolderSyncDecision.Local)? = nil,
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws {
    try requireCurrent()
    try withResolvedDirectory(account: account) { root in
      try Self.coordinatedSyncWrite(root) { coordinated in
        try FolderSyncLocal.requireSameURL(root, coordinated)
        // An editor may have saved during the download. Check again under the
        // same provider coordination as the exclusive sibling creation.
        if let original {
          _ = try FolderSyncLocal.read(
            name: original.name, expected: original.version, at: coordinated,
            expectedLineage: expectedLineage, requireCurrent: requireCurrent)
        }
        try FolderSyncLocal.create(
          name: name, bytes: bytes, at: coordinated, expectedLineage: expectedLineage,
          requireCurrent: requireCurrent)
      }
    }
  }

  /// Returns an opaque selected-directory identity followed by root-first path ancestry.
  public func syncFolderLineage(account: CloudAccount) throws -> [Data] {
    try withResolvedDirectory(account: account) { root in
      try Self.coordinatedRead(root, failure: .invalidFolder) { coordinated in
        try FolderSyncLocal.requireSameURL(root, coordinated)
        return try FolderSyncLocal.lineage(of: coordinated)
      }
    }
  }
}

enum FolderSyncLocal {
  // Keep foreground comparison work bounded even if thousands of files are individually eligible.
  private static let maximumFingerprintBytes = 256 * 1_024 * 1_024
  private static let chunkBytes = 64 * 1_024
  // Darwin's SF_DATALESS bit can be set on a provider placeholder outside iCloud.
  private static let datalessFlag: UInt32 = 0x4000_0000
  private static let metadataKeys: Set<URLResourceKey> = [
    .isHiddenKey, .isAliasFileKey, .isPackageKey, .isUbiquitousItemKey,
    .ubiquitousItemDownloadingStatusKey,
  ]

  static func inventory(
    at root: URL, maximumEntries: Int = FolderBackupSource.maximumEntries,
    expectedLineage: [Data]? = nil, requireCurrent: () throws -> Void = {}
  ) throws -> FolderSyncReview.Inventory<FolderSyncDecision.Local> {
    try withDirectory(root, expectedLineage: expectedLineage) { directory in
      let before = try descriptorStatus(directory, failure: .incompleteInventory)
      let names = try directNames(directory, limit: maximumEntries, requireCurrent: requireCurrent)
      let logicalNames = names.map { placeholderName($0) ?? $0 }
      let placeholderAliases = Set(
        names.compactMap(placeholderName).map(FolderSyncReview.foldedName))
      var reportedPlaceholders = Set<Data>()
      var budget = maximumFingerprintBytes
      var entries:
        [FolderSyncReview.Entry<FolderSyncDecision.Observation<FolderSyncDecision.Local>>] = []
      for name in logicalNames.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
        try check(requireCurrent)
        if placeholderAliases.contains(FolderSyncReview.foldedName(name)) {
          if reportedPlaceholders.insert(Data(name.utf8)).inserted {
            entries.append(.init(name: name, value: .unverified))
          }
          continue
        }
        let status = statusAt(directory, name)
        let value: FolderSyncDecision.Observation<FolderSyncDecision.Local>
        let child = root.appendingPathComponent(name)
        if let status, isDirectory(status), !isDataless(status), !name.hasPrefix("."),
          let hidden = try? child.resourceValues(forKeys: [.isHiddenKey]).isHidden, !hidden
        {
          value = .nonFile
        } else if FolderSyncReview.validCopyName(name), let status, isOrdinaryFile(status),
          status.st_size <= budget, isAvailable(at: child)
        {
          budget -= Int(status.st_size)
          do {
            let bytes = try load(
              name, in: directory, expected: status, requireCurrent: requireCurrent)
            value = .file(try fingerprint(bytes))
          } catch FolderSyncLocalError.sourceChanged {
            // Keep the occupied name when the provider refused or changed the file.
            value = .unverified
          }
        } else {
          value = .unverified
        }
        entries.append(.init(name: name, value: value))
      }
      try check(requireCurrent)
      guard sameSnapshot(before, try descriptorStatus(directory, failure: .incompleteInventory))
      else { throw FolderSyncLocalError.incompleteInventory }
      try verifyDirectory(directory, at: root)
      return .init(entries: entries, complete: true)
    }
  }

  static func read(
    name: String, expected: FolderSyncDecision.Local, at root: URL,
    expectedLineage: [Data]? = nil, requireCurrent: () throws -> Void = {}
  ) throws -> Data {
    guard FolderSyncReview.validCopyName(name) else { throw FolderSyncLocalError.invalidName }
    return try withDirectory(root, expectedLineage: expectedLineage) { directory in
      let parent = try descriptorStatus(directory, failure: .sourceChanged)
      let matches = try matchingNames(name, in: directory, requireCurrent: requireCurrent)
      guard matches.count == 1, let candidate = matches.first,
        candidate.utf8.elementsEqual(name.utf8), let status = statusAt(directory, name),
        isOrdinaryFile(status), isAvailable(at: root.appendingPathComponent(name))
      else { throw FolderSyncLocalError.sourceChanged }
      let bytes = try load(name, in: directory, expected: status, requireCurrent: requireCurrent)
      guard try fingerprint(bytes) == expected,
        sameSnapshot(parent, try descriptorStatus(directory, failure: .sourceChanged))
      else { throw FolderSyncLocalError.sourceChanged }
      try check(requireCurrent)
      try verifyDirectory(directory, at: root)
      return bytes
    }
  }

  static func create(
    name: String, bytes: Data, at root: URL, expectedLineage: [Data]? = nil,
    requireCurrent: () throws -> Void
  ) throws {
    guard FolderSyncReview.validCopyName(name) else { throw FolderSyncLocalError.invalidName }
    guard bytes.count <= FolderSyncReview.maximumFileBytes else {
      throw FolderSyncLocalError.storage
    }
    try check(requireCurrent)
    try withDirectory(root, expectedLineage: expectedLineage) { directory in
      guard try matchingNames(name, in: directory, requireCurrent: requireCurrent).isEmpty else {
        throw FolderSyncLocalError.occupied
      }
      let partial = ".pending-raiun-sync-\(UUID().uuidString.lowercased())"
      let file = Darwin.openat(
        directory, partial, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
      guard file >= 0 else { throw FolderSyncLocalError.storage }
      defer { Darwin.close(file) }
      let created = try descriptorStatus(file, failure: .cleanupRequired)
      var published = false
      do {
        let staged = try stage(bytes, in: file, requireCurrent: requireCurrent)
        guard try matchingNames(name, in: directory, requireCurrent: requireCurrent).isEmpty else {
          throw FolderSyncLocalError.occupied
        }
        guard let current = statusAt(directory, partial), sameSnapshot(staged, current) else {
          throw FolderSyncLocalError.storage
        }
        try check(requireCurrent)
        try verifyDirectory(directory, at: root)
        // The provider can reject exclusive rename. A copy or ordinary rename could overwrite.
        guard Darwin.renameatx_np(directory, partial, directory, name, UInt32(RENAME_EXCL)) == 0
        else {
          let reason = errno
          throw reason == EEXIST || reason == ENOTEMPTY
            ? FolderSyncLocalError.occupied : FolderSyncLocalError.storage
        }
        published = true
        try verifyPublication(bytes, file: file, name: name, directory: directory, root: root)
      } catch {
        if !published {
          try removePartial(partial, matching: created, from: directory)
        }
        throw error
      }
    }
  }

  static func lineage(of root: URL) throws -> [Data] {
    try withDirectory(root) { try lineage(of: root, directory: $0) }
  }

  private static func lineage(of root: URL, directory: Int32) throws -> [Data] {
    let canonical = root.resolvingSymlinksInPath().standardizedFileURL
    try verifyDirectory(directory, at: canonical)
    let status = try descriptorStatus(directory, failure: .sourceChanged)
    let identity = Data("raiun-sync-directory-v1\0\(status.st_dev)\0\(status.st_ino)".utf8)
    // Keep the leaf path hash last so ancestry and reservations continue to match.
    var lineage = [Data(SHA256.hash(data: identity))]
    var prefix = Data()
    for component in canonical.pathComponents {
      prefix.append(0)
      prefix.append(contentsOf: FolderSyncReview.foldedName(component).utf8)
      lineage.append(Data(SHA256.hash(data: prefix)))
    }
    return lineage
  }

  static func requireSameURL(_ expected: URL, _ actual: URL) throws {
    guard actual.isFileURL,
      expected.standardizedFileURL.path.utf8.elementsEqual(actual.standardizedFileURL.path.utf8)
    else { throw FolderBackupSourceError.invalidFolder }
  }

  private static func withDirectory<Value>(
    _ root: URL, expectedLineage: [Data]? = nil, work: (Int32) throws -> Value
  ) throws -> Value {
    guard root.isFileURL else { throw FolderBackupSourceError.invalidFolder }
    var status = stat()
    guard Darwin.lstat(root.path, &status) == 0, isDirectory(status), !isDataless(status) else {
      throw FolderBackupSourceError.invalidFolder
    }
    let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw FolderBackupSourceError.invalidFolder }
    defer { Darwin.close(directory) }
    guard sameIdentity(status, try descriptorStatus(directory, failure: .incompleteInventory))
    else { throw FolderBackupSourceError.invalidFolder }
    if let expectedLineage, try lineage(of: root, directory: directory) != expectedLineage {
      throw FolderSyncLocalError.sourceChanged
    }
    return try work(directory)
  }

  private static func directNames(
    _ directory: Int32, limit: Int, requireCurrent: () throws -> Void
  ) throws -> [String] {
    guard (1...FolderBackupSource.maximumEntries).contains(limit) else {
      throw FolderSyncLocalError.inventoryLimit
    }
    // openat gives each scan its own directory offset, unlike dup.
    let cursor = Darwin.openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard cursor >= 0 else { throw FolderSyncLocalError.incompleteInventory }
    guard let stream = Darwin.fdopendir(cursor) else {
      Darwin.close(cursor)
      throw FolderSyncLocalError.incompleteInventory
    }
    defer { Darwin.closedir(stream) }
    var names: [String] = []
    while true {
      try check(requireCurrent)
      errno = 0
      guard let entry = Darwin.readdir(stream) else {
        guard errno == 0 else { throw FolderSyncLocalError.incompleteInventory }
        return names
      }
      let length = Int(entry.pointee.d_namlen)
      guard (1...255).contains(length) else { throw FolderSyncLocalError.incompleteInventory }
      let name = withUnsafeBytes(of: &entry.pointee.d_name) {
        String(bytes: $0.prefix(length), encoding: .utf8)
      }
      guard let name else { throw FolderSyncLocalError.incompleteInventory }
      if name == "." || name == ".." { continue }
      guard names.count < limit else { throw FolderSyncLocalError.inventoryLimit }
      names.append(name)
    }
  }

  private static func matchingNames(
    _ name: String, in directory: Int32, requireCurrent: () throws -> Void
  ) throws -> [String] {
    let target = FolderSyncReview.foldedName(name)
    return try directNames(
      directory, limit: FolderBackupSource.maximumEntries, requireCurrent: requireCurrent
    ).filter { FolderSyncReview.foldedName(placeholderName($0) ?? $0) == target }
  }

  private static func placeholderName(_ name: String) -> String? {
    let suffix = ".icloud"
    guard name.hasPrefix("."), name.lowercased().hasSuffix(suffix) else { return nil }
    // A provider may expose an evicted file as ".filename.icloud".
    let logical = String(name.dropFirst().dropLast(suffix.count))
    return FolderSyncReview.validCopyName(logical) ? logical : nil
  }

  private static func isAvailable(at url: URL) -> Bool {
    guard let values = try? url.resourceValues(forKeys: metadataKeys), values.isHidden != true,
      values.isAliasFile == false, values.isPackage != true
    else { return false }
    return values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current
  }

  private static func load(
    _ name: String, in directory: Int32, expected: stat, requireCurrent: () throws -> Void
  ) throws -> Data {
    try check(requireCurrent)
    let file = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw FolderSyncLocalError.sourceChanged }
    defer { Darwin.close(file) }
    let before = try descriptorStatus(file, failure: .sourceChanged)
    guard isOrdinaryFile(before), sameSnapshot(before, expected) else {
      throw FolderSyncLocalError.sourceChanged
    }
    let bytes = try readBytes(file, length: Int(before.st_size)) { try check(requireCurrent) }
    guard sameSnapshot(before, try descriptorStatus(file, failure: .sourceChanged)),
      let after = statusAt(directory, name), sameSnapshot(before, after)
    else { throw FolderSyncLocalError.sourceChanged }
    return bytes
  }

  private static func stage(
    _ bytes: Data, in file: Int32, requireCurrent: () throws -> Void
  ) throws -> stat {
    try bytes.withUnsafeBytes { payload in
      var written = 0
      while written < payload.count {
        try check(requireCurrent)
        guard let start = payload.baseAddress else { throw FolderSyncLocalError.storage }
        let count = Darwin.write(
          file, start.advanced(by: written), min(chunkBytes, payload.count - written))
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw FolderSyncLocalError.storage }
        written += count
      }
    }
    guard Darwin.fsync(file) == 0 else { throw FolderSyncLocalError.storage }
    let snapshot = try descriptorStatus(file, failure: .storage)
    guard isOrdinaryFile(snapshot), snapshot.st_size == bytes.count,
      try readBytes(file, length: bytes.count, check: { try check(requireCurrent) }) == bytes,
      sameSnapshot(snapshot, try descriptorStatus(file, failure: .storage))
    else { throw FolderSyncLocalError.storage }
    return snapshot
  }

  private static func verifyPublication(
    _ bytes: Data, file: Int32, name: String, directory: Int32, root: URL
  ) throws {
    do {
      let published = try descriptorStatus(file, failure: .publicationUncertain)
      let matches = try matchingNames(name, in: directory, requireCurrent: {})
      guard isOrdinaryFile(published), published.st_size == bytes.count,
        matches.count == 1, let candidate = matches.first, candidate.utf8.elementsEqual(name.utf8),
        try readBytes(file, length: bytes.count, check: {}) == bytes,
        let current = statusAt(directory, name), sameSnapshot(published, current)
      else { throw FolderSyncLocalError.publicationUncertain }
      try verifyDirectory(directory, at: root)
    } catch {
      // A committed file is user data. An uncertain result is left for the review to reconcile.
      throw FolderSyncLocalError.publicationUncertain
    }
  }

  private static func readBytes(_ file: Int32, length: Int, check: () throws -> Void) throws -> Data
  {
    var bytes = Data(capacity: length)
    var buffer = [UInt8](repeating: 0, count: min(chunkBytes, length + 1))
    while true {
      try check()
      let size = min(buffer.count, length - bytes.count + 1)
      let offset = off_t(bytes.count)
      let count = buffer.withUnsafeMutableBytes { Darwin.pread(file, $0.baseAddress, size, offset) }
      if count < 0 && errno == EINTR { continue }
      guard count >= 0, count <= length - bytes.count else {
        throw FolderSyncLocalError.sourceChanged
      }
      if count == 0 {
        guard bytes.count == length else { throw FolderSyncLocalError.sourceChanged }
        return bytes
      }
      bytes.append(contentsOf: buffer.prefix(count))
    }
  }

  private static func fingerprint(_ bytes: Data) throws -> FolderSyncDecision.Local {
    let hex = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    guard let version = FolderSyncDecision.Local(sha256: hex) else {
      throw FolderSyncLocalError.sourceChanged
    }
    return version
  }

  private static func verifyDirectory(_ directory: Int32, at root: URL) throws {
    var current = stat()
    guard Darwin.lstat(root.path, &current) == 0, isDirectory(current), !isDataless(current),
      sameIdentity(current, try descriptorStatus(directory, failure: .incompleteInventory))
    else { throw FolderBackupSourceError.invalidFolder }
  }

  private static func descriptorStatus(_ file: Int32, failure: FolderSyncLocalError) throws -> stat
  {
    var status = stat()
    guard Darwin.fstat(file, &status) == 0 else { throw failure }
    return status
  }

  private static func statusAt(_ directory: Int32, _ name: String) -> stat? {
    var status = stat()
    guard Darwin.fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
    return status
  }

  private static func removePartial(
    _ partial: String, matching original: stat, from directory: Int32
  )
    throws
  {
    var current = stat()
    guard Darwin.fstatat(directory, partial, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return }
      throw FolderSyncLocalError.cleanupRequired
    }
    guard sameIdentity(current, original), Darwin.unlinkat(directory, partial, 0) == 0 else {
      throw FolderSyncLocalError.cleanupRequired
    }
  }

  private static func isDataless(_ status: stat) -> Bool { status.st_flags & datalessFlag != 0 }

  private static func isDirectory(_ status: stat) -> Bool { status.st_mode & S_IFMT == S_IFDIR }

  private static func isOrdinaryFile(_ status: stat) -> Bool {
    status.st_mode & S_IFMT == S_IFREG && status.st_nlink == 1 && !isDataless(status)
      && status.st_size >= 0 && status.st_size <= FolderSyncReview.maximumFileBytes
  }

  private static func sameIdentity(_ left: stat, _ right: stat) -> Bool {
    left.st_dev == right.st_dev && left.st_ino == right.st_ino && left.st_mode == right.st_mode
  }

  private static func sameSnapshot(_ left: stat, _ right: stat) -> Bool {
    sameIdentity(left, right) && left.st_nlink == right.st_nlink && left.st_size == right.st_size
      && left.st_flags == right.st_flags
      && left.st_mtimespec.tv_sec == right.st_mtimespec.tv_sec
      && left.st_mtimespec.tv_nsec == right.st_mtimespec.tv_nsec
      && left.st_ctimespec.tv_sec == right.st_ctimespec.tv_sec
      && left.st_ctimespec.tv_nsec == right.st_ctimespec.tv_nsec
  }

  private static func check(_ requireCurrent: () throws -> Void) throws {
    try Task.checkCancellation()
    try requireCurrent()
  }
}
