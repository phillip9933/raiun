import CryptoKit
import Darwin
import Foundation
import Synchronization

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
    account: CloudAccount, expectedLineage: [Data], path: FolderSyncPath = .init(),
    observeFileIdentity: Bool = false, requireCurrent: @escaping @Sendable () throws -> Void = {}
  ) throws -> FolderSyncReview.Inventory<FolderSyncDecision.Local> {
    try requireCurrent()
    return try withResolvedDirectory(account: account) { root in
      let target = try FolderSyncLocal.location(
        at: root, expectedLineage: expectedLineage, path: path)
      return try Self.coordinatedRead(target.url, failure: .incompleteInventory) { coordinated in
        try FolderSyncLocal.requireSameURL(target.url, coordinated)
        try FolderSyncLocal.requireLocation(at: root, expectedLineage: expectedLineage, path: path)
        let result = try FolderSyncLocal.inventory(
          at: coordinated, expectedLineage: target.lineage,
          observeFileIdentity: observeFileIdentity, requireCurrent: requireCurrent)
        try FolderSyncLocal.requireLocation(at: root, expectedLineage: expectedLineage, path: path)
        return result
      }
    }
  }

  public func syncRead(
    name: String, expected: FolderSyncDecision.Local, account: CloudAccount,
    expectedLineage: [Data], path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () throws -> Void = {}
  ) throws -> Data {
    try requireCurrent()
    return try syncAccess(account: account, expectedLineage: expectedLineage, path: path) {
      url, lineage in
      try FolderSyncLocal.read(
        name: name, expected: expected, at: url, expectedLineage: lineage,
        requireCurrent: requireCurrent)
    }
  }

  /// Copies the exact reviewed bytes into a private stage without retaining the file in memory.
  public func syncStage(
    name: String, expected: FolderSyncDecision.Local, account: CloudAccount,
    expectedLineage: [Data], path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws -> FolderSyncStage {
    try requireCurrent()
    return try syncAccess(account: account, expectedLineage: expectedLineage, path: path) {
      url, lineage in
      try FolderSyncLocal.stage(
        name: name, expected: expected, at: url, expectedLineage: lineage,
        requireCurrent: requireCurrent)
    }
  }

  /// Independently reopens and hashes the reviewed source without making another copy.
  public func syncVerify(
    name: String, expected: FolderSyncDecision.Local, account: CloudAccount,
    expectedLineage: [Data], path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws {
    try requireCurrent()
    try syncAccess(account: account, expectedLineage: expectedLineage, path: path) { url, lineage in
      try FolderSyncLocal.verify(
        name: name, expected: expected, at: url, expectedLineage: lineage,
        requireCurrent: requireCurrent)
    }
  }

  private func syncAccess<Value: Sendable>(
    account: CloudAccount, expectedLineage: [Data], path: FolderSyncPath,
    work: @escaping @Sendable (URL, [Data]) throws -> Value
  ) throws -> Value {
    return try withResolvedDirectory(account: account) { root in
      let target = try FolderSyncLocal.location(
        at: root, expectedLineage: expectedLineage, path: path)
      return try Self.coordinatedRead(target.url, failure: .sourceChanged) { coordinated in
        try FolderSyncLocal.requireSameURL(target.url, coordinated)
        try FolderSyncLocal.requireLocation(at: root, expectedLineage: expectedLineage, path: path)
        let result = try work(coordinated, target.lineage)
        try FolderSyncLocal.requireLocation(at: root, expectedLineage: expectedLineage, path: path)
        return result
      }
    }
  }

  public func syncCreate(
    name: String, bytes: Data, account: CloudAccount, expectedLineage: [Data],
    preserving original: (name: String, version: FolderSyncDecision.Local)? = nil,
    path: FolderSyncPath = .init(),
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws {
    try syncCreate(
      name: name, payload: .bytes(bytes), account: account, expectedLineage: expectedLineage,
      preserving: original, path: path, requireCurrent: requireCurrent)
  }

  public func syncCreate(
    name: String, stage: FolderSyncStage, account: CloudAccount, expectedLineage: [Data],
    preserving original: (name: String, version: FolderSyncDecision.Local)? = nil,
    path: FolderSyncPath = .init(),
    deadline: ContinuousClock.Instant? = nil, requireCurrent: @escaping @Sendable () throws -> Void
  ) throws {
    try syncCreate(
      name: name, payload: .stage(stage), account: account, expectedLineage: expectedLineage,
      preserving: original, path: path, deadline: deadline, requireCurrent: requireCurrent)
  }

  private func syncCreate(
    name: String, payload: FolderSyncLocal.Payload, account: CloudAccount, expectedLineage: [Data],
    preserving original: (name: String, version: FolderSyncDecision.Local)?, path: FolderSyncPath,
    deadline: ContinuousClock.Instant? = nil, requireCurrent: @escaping @Sendable () throws -> Void
  ) throws {
    try requireCurrent()
    try withResolvedDirectory(account: account) { root in
      let target = try FolderSyncLocal.location(
        at: root, expectedLineage: expectedLineage, path: path)
      try Self.coordinatedSyncWrite(target.url) { coordinated in
        try FolderSyncLocal.requireSameURL(target.url, coordinated)
        let verifyLocation = {
          try FolderSyncLocal.requireLocation(
            at: root, expectedLineage: expectedLineage, path: path)
        }
        try verifyLocation()
        try FolderSyncLocal.create(
          name: name, payload: payload, at: coordinated, expectedLineage: target.lineage,
          preserving: original,
          deadline: deadline, verifyLocation: verifyLocation, requireCurrent: requireCurrent)
      }
    }
  }

  public func syncChildIdentity(
    name: String, account: CloudAccount, expectedLineage: [Data], path: FolderSyncPath
  ) throws -> Data {
    try withResolvedDirectory(account: account) { root in
      let target = try FolderSyncLocal.location(
        at: root, expectedLineage: expectedLineage, path: path)
      return try Self.coordinatedRead(target.url, failure: .incompleteInventory) { coordinated in
        try FolderSyncLocal.requireSameURL(target.url, coordinated)
        return try FolderSyncLocal.childIdentity(
          name, at: root, expectedLineage: expectedLineage, path: path)
      }
    }
  }

  /// Create one reviewed child in the original Files grant.
  public func syncCreateEmptyFolder(
    name: String, account: CloudAccount, expectedLineage: [Data], path: FolderSyncPath,
    requireCurrent: @escaping @Sendable () throws -> Void
  ) throws -> Data {
    try requireCurrent()
    return try withResolvedDirectory(account: account) { root in
      let target = try FolderSyncLocal.location(
        at: root, expectedLineage: expectedLineage, path: path)
      let result = Mutex<Data?>(nil)
      try Self.coordinatedSyncWrite(target.url) { coordinated in
        try FolderSyncLocal.requireSameURL(target.url, coordinated)
        let identity = try FolderSyncLocal.createEmptyFolder(
          name: name, at: root, expectedLineage: expectedLineage, path: path,
          requireCurrent: requireCurrent)
        result.withLock { $0 = identity }
      }
      guard let identity = result.withLock({ $0 }) else {
        throw FolderSyncLocalError.publicationUncertain
      }
      return identity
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
  enum Payload: Sendable {
    case bytes(Data)
    case stage(FolderSyncStage)

    func fingerprint() throws -> FolderSyncDecision.Local {
      switch self {
      case .bytes(let bytes):
        guard bytes.count <= FolderSyncReview.maximumFileBytes else {
          throw FolderSyncLocalError.storage
        }
        return try FolderSyncLocal.fingerprint(SHA256.hash(data: bytes), size: Int64(bytes.count))
      case .stage(let stage): return try stage.fingerprint()
      }
    }
  }

  private static let chunkBytes = 64 * 1_024
  // Darwin's SF_DATALESS bit can be set on a provider placeholder outside iCloud.
  private static let datalessFlag: UInt32 = 0x4000_0000
  private static let metadataKeys: Set<URLResourceKey> = [
    .isHiddenKey, .isAliasFileKey, .isPackageKey, .isUbiquitousItemKey,
    .ubiquitousItemDownloadingStatusKey,
  ]

  static func location(
    at root: URL, expectedLineage: [Data], path: FolderSyncPath
  ) throws -> (url: URL, lineage: [Data]) {
    guard !path.steps.isEmpty else { return (root, expectedLineage) }
    return try walk(path.steps[...], at: root, expectedLineage: expectedLineage) { url, directory in
      (url, try lineage(of: url, directory: directory))
    }
  }

  static func requireLocation(at root: URL, expectedLineage: [Data], path: FolderSyncPath) throws {
    guard !path.steps.isEmpty else { return }
    _ = try location(at: root, expectedLineage: expectedLineage, path: path)
  }

  static func childIdentity(
    _ name: String, at root: URL, expectedLineage: [Data], path: FolderSyncPath
  ) throws -> Data {
    try walk(path.steps[...], at: root, expectedLineage: expectedLineage) { url, directory in
      try withChild(name, at: url, in: directory) { _, child in
        let identity = try directoryIdentity(child)
        guard identity != expectedLineage.first,
          !path.steps.contains(where: { $0.localID == identity })
        else { throw FolderSyncLocalError.sourceChanged }
        return identity
      }
    }
  }

  private static func walk<Value>(
    _ steps: ArraySlice<FolderSyncPath.Step>, at root: URL, expectedLineage: [Data],
    work: (URL, Int32) throws -> Value
  ) throws -> Value {
    func descend(_ remaining: ArraySlice<FolderSyncPath.Step>, at url: URL, in descriptor: Int32)
      throws -> Value
    {
      try Task.checkCancellation()
      guard let step = remaining.first else { return try work(url, descriptor) }
      return try withChild(step.name, at: url, in: descriptor) { child, fd in
        guard step.localID != expectedLineage.first, try directoryIdentity(fd) == step.localID
        else {
          throw FolderSyncLocalError.sourceChanged
        }
        return try descend(remaining.dropFirst(), at: child, in: fd)
      }
    }
    return try withDirectory(root, expectedLineage: expectedLineage) {
      let value = try descend(steps, at: root, in: $0)
      try verifyDirectory($0, at: root)
      return value
    }
  }

  private static func withChild<Value>(
    _ name: String, at parent: URL, in directory: Int32, work: (URL, Int32) throws -> Value
  ) throws -> Value {
    guard FolderSyncReview.validLocalEditName(name) else { throw FolderSyncLocalError.invalidName }
    let child = parent.appendingPathComponent(name, isDirectory: true)
    guard let status = statusAt(directory, name), isDirectory(status), !isDataless(status),
      try hasExactChild(name, in: directory), isDirectoryAvailable(at: child)
    else { throw FolderSyncLocalError.sourceChanged }
    let fd = Darwin.openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw FolderSyncLocalError.sourceChanged }
    defer { Darwin.close(fd) }
    guard sameIdentity(status, try descriptorStatus(fd, failure: .sourceChanged)) else {
      throw FolderSyncLocalError.sourceChanged
    }
    try verifyDirectory(fd, at: child)
    let value = try work(child, fd)
    guard try hasExactChild(name, in: directory), isDirectoryAvailable(at: child) else {
      throw FolderSyncLocalError.sourceChanged
    }
    try verifyDirectory(fd, at: child)
    return value
  }

  private static func hasExactChild(_ name: String, in directory: Int32) throws -> Bool {
    let names = try matchingNames(name, in: directory, requireCurrent: {})
    return names.count == 1 && names[0].utf8.elementsEqual(name.utf8)
  }

  private static func fileIdentity(_ status: stat) -> Data {
    Data("file-v1/\(status.st_dev)/\(status.st_ino)".utf8)
  }

  static func inventory(
    at root: URL, maximumEntries: Int = FolderBackupSource.maximumEntries,
    expectedLineage: [Data]? = nil, observeFileIdentity: Bool = false,
    requireCurrent: () throws -> Void = {}
  ) throws -> FolderSyncReview.Inventory<FolderSyncDecision.Local> {
    try withDirectory(root, expectedLineage: expectedLineage) { directory in
      let before = try descriptorStatus(directory, failure: .incompleteInventory)
      let names = try directNames(directory, limit: maximumEntries, requireCurrent: requireCurrent)
      let logicalNames = names.map { placeholderName($0) ?? $0 }
      let placeholderAliases = Set(
        names.compactMap(placeholderName).map(FolderSyncReview.foldedName))
      var reportedPlaceholders = Set<Data>()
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
        if let status, isDirectory(status), !isDataless(status),
          FolderSyncReview.validLocalEditName(name), isDirectoryAvailable(at: child)
        {
          value = .nonFile
        } else if FolderSyncReview.validCopyName(name), let status, isOrdinaryFile(status),
          isAvailable(at: child)
        {
          do {
            value = try withSourceFile(
              name, in: directory, expected: status, requireCurrent: requireCurrent
            ) { file in
              let version = try hashFile(
                file, size: Int64(status.st_size), requireCurrent: requireCurrent)
              return .file(
                observeFileIdentity && status.st_ino != 0
                  ? version.identified(by: fileIdentity(status)) : version)
            }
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
    try withReviewedFile(
      name: name, expected: expected, at: root, expectedLineage: expectedLineage,
      requireCurrent: requireCurrent
    ) { file, size in
      guard size <= FolderSyncReview.maximumFileBytes else {
        throw FolderSyncLocalError.sourceChanged
      }
      var bytes = Data(capacity: Int(size))
      let actual = try hashFile(file, size: size, requireCurrent: requireCurrent) {
        bytes.append($0)
      }
      guard actual == expected else { throw FolderSyncLocalError.sourceChanged }
      return bytes
    }
  }

  static func stage(
    name: String, expected: FolderSyncDecision.Local, at root: URL,
    expectedLineage: [Data]? = nil, requireCurrent: () throws -> Void
  ) throws -> FolderSyncStage {
    try withReviewedFile(
      name: name, expected: expected, at: root, expectedLineage: expectedLineage,
      requireCurrent: requireCurrent
    ) { file, size in
      let stage = try FolderSyncStage(expectedSize: size)
      do {
        try readChunks(file, size: size, requireCurrent: requireCurrent, consume: stage.append)
        guard try stage.seal() == expected else { throw FolderSyncLocalError.sourceChanged }
      } catch {
        try stage.discard()
        throw error
      }
      return stage
    }
  }

  static func verify(
    name: String, expected: FolderSyncDecision.Local, at root: URL,
    expectedLineage: [Data]? = nil, requireCurrent: () throws -> Void
  ) throws {
    try withReviewedFile(
      name: name, expected: expected, at: root, expectedLineage: expectedLineage,
      requireCurrent: requireCurrent
    ) { file, size in
      guard try hashFile(file, size: size, requireCurrent: requireCurrent) == expected else {
        throw FolderSyncLocalError.sourceChanged
      }
    }
  }

  private static func withReviewedFile<Value>(
    name: String, expected: FolderSyncDecision.Local, at root: URL,
    expectedLineage: [Data]?, requireCurrent: () throws -> Void,
    work: (Int32, Int64) throws -> Value
  ) throws -> Value {
    guard FolderSyncReview.validCopyName(name) else { throw FolderSyncLocalError.invalidName }
    return try withDirectory(root, expectedLineage: expectedLineage) { directory in
      let parent = try descriptorStatus(directory, failure: .sourceChanged)
      let matches = try matchingNames(name, in: directory, requireCurrent: requireCurrent)
      guard matches.count == 1, let candidate = matches.first,
        candidate.utf8.elementsEqual(name.utf8), let status = statusAt(directory, name),
        expected.providerIdentity.map({ $0 == fileIdentity(status) }) ?? true,
        isOrdinaryFile(status), expected.size.map({ $0 == status.st_size }) ?? true,
        isAvailable(at: root.appendingPathComponent(name))
      else { throw FolderSyncLocalError.sourceChanged }
      let result = try withSourceFile(
        name, in: directory, expected: status, requireCurrent: requireCurrent
      ) { file in
        try work(file, Int64(status.st_size))
      }
      guard sameSnapshot(parent, try descriptorStatus(directory, failure: .sourceChanged))
      else { throw FolderSyncLocalError.sourceChanged }
      try check(requireCurrent)
      try verifyDirectory(directory, at: root)
      return result
    }
  }

  static func create(
    name: String, bytes: Data, at root: URL, expectedLineage: [Data]? = nil,
    verifyLocation: () throws -> Void = {}, requireCurrent: () throws -> Void
  ) throws {
    try create(
      name: name, payload: .bytes(bytes), at: root, expectedLineage: expectedLineage,
      verifyLocation: verifyLocation, requireCurrent: requireCurrent)
  }

  static func create(
    name: String, payload: Payload, at root: URL, expectedLineage: [Data]? = nil,
    preserving original: (name: String, version: FolderSyncDecision.Local)? = nil,
    deadline: ContinuousClock.Instant? = nil, verifyLocation: () throws -> Void = {},
    requireCurrent: () throws -> Void
  ) throws {
    guard FolderSyncReview.validCopyName(name) else { throw FolderSyncLocalError.invalidName }
    try check(requireCurrent)
    let expected = try payload.fingerprint()
    guard let size = expected.size else { throw FolderSyncLocalError.storage }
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
        let staged = try writeAndVerify(
          payload, expected: expected, size: size, to: file, requireCurrent: requireCurrent)
        // An editor may have saved while the incoming bytes were being written.
        if let original {
          try verify(
            name: original.name, expected: original.version, at: root,
            expectedLineage: expectedLineage, requireCurrent: requireCurrent)
        }
        guard try matchingNames(name, in: directory, requireCurrent: requireCurrent).isEmpty else {
          throw FolderSyncLocalError.occupied
        }
        try verifyLocation()
        try check(requireCurrent)
        try verifyDirectory(directory, at: root)
        guard let current = statusAt(directory, partial), sameSnapshot(staged, current) else {
          throw FolderSyncLocalError.storage
        }
        try FolderSyncPreview.requireTimeRemaining(until: deadline)
        // The provider can reject exclusive rename. A copy or ordinary rename could overwrite.
        guard Darwin.renameatx_np(directory, partial, directory, name, UInt32(RENAME_EXCL)) == 0
        else {
          let reason = errno
          throw reason == EEXIST || reason == ENOTEMPTY
            ? FolderSyncLocalError.occupied : FolderSyncLocalError.storage
        }
        published = true
        try verifyPublication(
          expected, size: size, file: file, name: name, directory: directory, root: root,
          requireCurrent: requireCurrent)
        do { try verifyLocation() } catch { throw FolderSyncLocalError.publicationUncertain }
      } catch {
        if !published {
          try removePartial(partial, matching: created, from: directory)
        }
        throw error
      }
    }
  }

  static func createEmptyFolder(
    name: String, at root: URL, expectedLineage: [Data], path: FolderSyncPath,
    requireCurrent: () throws -> Void
  ) throws -> Data {
    guard FolderSyncReview.validLocalEditName(name) else { throw FolderSyncLocalError.invalidName }
    try check(requireCurrent)
    var created = false
    do {
      return try walk(path.steps[...], at: root, expectedLineage: expectedLineage) {
        parent, directory in
        let before = try descriptorStatus(directory, failure: .sourceChanged)
        guard try matchingNames(name, in: directory, requireCurrent: requireCurrent).isEmpty else {
          throw FolderSyncLocalError.occupied
        }
        try check(requireCurrent)
        try requireLocation(at: root, expectedLineage: expectedLineage, path: path)
        try verifyDirectory(directory, at: parent)
        var exact = stat()
        if Darwin.fstatat(directory, name, &exact, AT_SYMLINK_NOFOLLOW) == 0 {
          throw FolderSyncLocalError.occupied
        }
        guard errno == ENOENT,
          sameSnapshot(before, try descriptorStatus(directory, failure: .sourceChanged))
        else { throw FolderSyncLocalError.sourceChanged }
        // The exact name is reserved atomically even when another writer appears.
        guard Darwin.mkdirat(directory, name, mode_t(0o700)) == 0 else {
          let reason = errno
          throw reason == EEXIST ? FolderSyncLocalError.occupied : FolderSyncLocalError.storage
        }
        created = true
        guard let published = statusAt(directory, name) else {
          throw FolderSyncLocalError.publicationUncertain
        }
        return try withChild(name, at: parent, in: directory) { _, child in
          let opened = try descriptorStatus(child, failure: .publicationUncertain)
          let identity = try directoryIdentity(child)
          guard published.st_dev == before.st_dev, sameIdentity(published, opened),
            identity != expectedLineage.first,
            !path.steps.contains(where: { $0.localID == identity }),
            try directNames(child, limit: 1, requireCurrent: requireCurrent).isEmpty,
            sameSnapshot(opened, try descriptorStatus(child, failure: .publicationUncertain))
          else { throw FolderSyncLocalError.publicationUncertain }
          return identity
        }
      }
    } catch {
      // The new directory belongs to the user even when the final outcome is uncertain.
      if created { throw FolderSyncLocalError.publicationUncertain }
      throw error
    }
  }

  static func lineage(of root: URL) throws -> [Data] {
    try withDirectory(root) { try lineage(of: root, directory: $0) }
  }

  private static func lineage(of root: URL, directory: Int32) throws -> [Data] {
    let canonical = root.resolvingSymlinksInPath().standardizedFileURL
    try verifyDirectory(directory, at: canonical)
    // Keep the leaf path hash last so ancestry and reservations continue to match.
    var lineage = [try directoryIdentity(directory)]
    var prefix = Data()
    for component in canonical.pathComponents {
      prefix.append(0)
      prefix.append(contentsOf: FolderSyncReview.foldedName(component).utf8)
      lineage.append(Data(SHA256.hash(data: prefix)))
    }
    return lineage
  }

  private static func directoryIdentity(_ directory: Int32) throws -> Data {
    let status = try descriptorStatus(directory, failure: .sourceChanged)
    let identity = Data("raiun-sync-directory-v1\0\(status.st_dev)\0\(status.st_ino)".utf8)
    return Data(SHA256.hash(data: identity))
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

  private static func isDirectoryAvailable(at url: URL) -> Bool {
    guard let values = try? url.resourceValues(forKeys: metadataKeys),
      values.isHidden == false, values.isAliasFile == false, values.isPackage == false
    else { return false }
    return values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current
  }

  private static func isAvailable(at url: URL) -> Bool {
    guard let values = try? url.resourceValues(forKeys: metadataKeys), values.isHidden != true,
      values.isAliasFile == false, values.isPackage != true
    else { return false }
    return values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current
  }

  private static func withSourceFile<Value>(
    _ name: String, in directory: Int32, expected: stat, requireCurrent: () throws -> Void,
    work: (Int32) throws -> Value
  ) throws -> Value {
    try check(requireCurrent)
    let file = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw FolderSyncLocalError.sourceChanged }
    defer { Darwin.close(file) }
    let before = try descriptorStatus(file, failure: .sourceChanged)
    guard isOrdinaryFile(before), sameSnapshot(before, expected) else {
      throw FolderSyncLocalError.sourceChanged
    }
    let result = try work(file)
    try check(requireCurrent)
    guard sameSnapshot(before, try descriptorStatus(file, failure: .sourceChanged)),
      let after = statusAt(directory, name), sameSnapshot(before, after)
    else { throw FolderSyncLocalError.sourceChanged }
    return result
  }

  private static func writeAndVerify(
    _ payload: Payload, expected: FolderSyncDecision.Local, size: Int64, to file: Int32,
    requireCurrent: () throws -> Void
  ) throws -> stat {
    switch payload {
    case .bytes(let bytes): try write(bytes, to: file, requireCurrent: requireCurrent)
    case .stage(let stage):
      try stage.read(requireCurrent: requireCurrent) {
        try write($0, to: file, requireCurrent: requireCurrent)
      }
    }
    try check(requireCurrent)
    guard Darwin.fsync(file) == 0 else { throw FolderSyncLocalError.storage }
    let snapshot = try descriptorStatus(file, failure: .storage)
    guard isOrdinaryFile(snapshot), snapshot.st_size == size,
      try hashFile(file, size: size, requireCurrent: requireCurrent) == expected,
      sameSnapshot(snapshot, try descriptorStatus(file, failure: .storage))
    else { throw FolderSyncLocalError.storage }
    return snapshot
  }

  private static func write(_ bytes: Data, to file: Int32, requireCurrent: () throws -> Void)
    throws
  {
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
  }

  private static func verifyPublication(
    _ expected: FolderSyncDecision.Local, size: Int64, file: Int32, name: String,
    directory: Int32, root: URL, requireCurrent: () throws -> Void
  ) throws {
    do {
      let published = try descriptorStatus(file, failure: .publicationUncertain)
      guard isOrdinaryFile(published), published.st_size == size,
        try hashFile(file, size: size, requireCurrent: requireCurrent) == expected
      else { throw FolderSyncLocalError.publicationUncertain }
      let matches = try matchingNames(name, in: directory, requireCurrent: requireCurrent)
      guard
        matches.count == 1, let candidate = matches.first, candidate.utf8.elementsEqual(name.utf8),
        let current = statusAt(directory, name), sameSnapshot(published, current)
      else { throw FolderSyncLocalError.publicationUncertain }
      try verifyDirectory(directory, at: root)
    } catch {
      // A committed file is user data. An uncertain result is left for the review to reconcile.
      throw FolderSyncLocalError.publicationUncertain
    }
  }

  private static func readChunks(
    _ file: Int32, size: Int64, requireCurrent: () throws -> Void,
    consume: (Data) throws -> Void
  ) throws {
    var offset: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: chunkBytes)
    while true {
      try check(requireCurrent)
      let remaining = size - offset
      // Try one trailing byte to detect growth without overflowing the largest off_t.
      let requested = remaining >= chunkBytes ? chunkBytes : Int(remaining) + 1
      let count = buffer.withUnsafeMutableBytes {
        Darwin.pread(file, $0.baseAddress, requested, off_t(offset))
      }
      if count < 0 && errno == EINTR { continue }
      guard count >= 0, count <= remaining else {
        throw FolderSyncLocalError.sourceChanged
      }
      if count == 0 {
        guard offset == size else { throw FolderSyncLocalError.sourceChanged }
        return
      }
      try consume(Data(buffer.prefix(count)))
      offset += Int64(count)
    }
  }

  private static func hashFile(
    _ file: Int32, size: Int64, requireCurrent: () throws -> Void,
    consume: (Data) throws -> Void = { _ in }
  ) throws -> FolderSyncDecision.Local {
    var hasher = SHA256()
    try readChunks(file, size: size, requireCurrent: requireCurrent) { chunk in
      hasher.update(data: chunk)
      try consume(chunk)
    }
    return try fingerprint(hasher.finalize(), size: size)
  }

  private static func fingerprint(_ digest: some Sequence<UInt8>, size: Int64) throws
    -> FolderSyncDecision.Local
  {
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    guard let version = FolderSyncDecision.Local(sha256: hex, size: size) else {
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
      && status.st_size >= 0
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
