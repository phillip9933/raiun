import Darwin
import Foundation
import Synchronization

public struct StagedUploadFile: Hashable, Sendable {
  public let id: UUID
  public let accountID: String
  public let length: Int64
  public let url: URL
}

public struct UploadStagingCleanup: Equatable, Sendable {
  public let removed: Int
  /// True means call again before reporting cleanup complete. The last full batch may be empty now.
  public let more: Bool
}

public enum UploadStagingError: Error, Equatable, Sendable {
  case invalidPath, invalidSource, sourceChanged, sizeLimit, localStorage, cleanupFailed
}

/// Identifies the private names an interrupted staging operation may still own.
public struct UploadStagingCleanupReceipt: Error, Hashable, Sendable {
  public let id: UUID
  public let accountID: String
  /// True when the operation linked the final name before it failed.
  public let published: Bool
  public let wasCancelled: Bool
  fileprivate let root: URL
  fileprivate let accountDevice: dev_t
  fileprivate let accountInode: ino_t
}

/// Copies caller-granted files into opaque account-owned upload sources. The caller
/// holds its source access grant throughout import and does not modify the source.
/// Keep returned files immutable until upload finishes. Serialize cleanup with imports
/// and uploads: cancel and await active work before startup or account-removal cleanup.
/// Private directory ownership is required; metadata checks do not defeat a hostile
/// concurrent writer in this process. This primitive does not manage account admission.
public struct UploadStaging: Sendable {
  private static let chunkBytes = 64 * 1_024
  private static let cleanupBatch = 128
  private let root: URL

  public init(root: URL) throws {
    try Self.validateLocalURL(root)
    let canonical = root.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
    guard canonical.path != "/", !canonical.lastPathComponent.isEmpty else {
      throw UploadStagingError.invalidPath
    }
    self.root = canonical
  }

  public func importFile(
    from source: URL, accountID: String, maximumBytes: Int64,
    progress: @escaping @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws -> StagedUploadFile {
    try Task.checkCancellation()
    guard maximumBytes >= 0 else { throw UploadStagingError.sizeLimit }
    try Self.validateLocalURL(source)
    guard !source.hasDirectoryPath else { throw UploadStagingError.invalidSource }
    let input = source.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(source.lastPathComponent)
    let sourceFD = Darwin.open(input.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard sourceFD >= 0 else { throw UploadStagingError.invalidSource }
    defer { Darwin.close(sourceFD) }
    let original = try SourceFingerprint(descriptor: sourceFD, path: input)
    guard original.length <= maximumBytes else { throw UploadStagingError.sizeLimit }
    return try await stage(accountID: accountID, length: original.length) { destination in
      try await Self.copy(
        source: sourceFD, destination: destination, expectedLength: original.length,
        progress: progress)
      guard try SourceFingerprint(descriptor: sourceFD, path: input) == original else {
        throw UploadStagingError.sourceChanged
      }
    }
  }

  /// Copies one reviewed folder entry while both its provider grant and its
  /// coordinated read are held. The returned file uses the ordinary upload store.
  public func importBackupFile(
    _ file: FolderBackupFile, from source: FolderBackupSource, account: CloudAccount,
    checkAdmission: @escaping @Sendable () throws -> Void = {}
  ) async throws -> StagedUploadFile {
    try Task.checkCancellation()
    try checkAdmission()
    guard file.size >= 0 else { throw UploadStagingError.invalidSource }
    return try await stage(accountID: account.id, length: file.size) { destination in
      try source.readFile(file, account: account) { root, leaf in
        try Self.copyBackupFile(
          file, root: root, leaf: leaf, to: destination, checkAdmission: checkAdmission)
      }
    }
  }

  /// Retire the incoming envelope only after its private account upload copy commits.
  public func importIncomingShare(
    _ item: ShareHandoffMetadata, from inbox: ShareHandoffStore, accountID: String
  ) async throws -> StagedUploadFile {
    guard item.length >= 0, item.length <= ShareHandoffStore.maximumPayloadBytes else {
      throw UploadStagingError.sizeLimit
    }
    var claim: ShareHandoffStore.Claim?
    let staged = try await stage(accountID: accountID, length: item.length) { destination in
      claim = try inbox.claim(item.id) { metadata, chunk in
        guard metadata.id == item.id, metadata.length == item.length,
          metadata.filename.utf8.elementsEqual(item.filename.utf8)
        else { throw UploadStagingError.sourceChanged }
        try chunk.withUnsafeBytes { try Self.write($0, to: destination) }
      }
    }
    do {
      try Task.checkCancellation()
      guard let claim else { throw UploadStagingError.invalidSource }
      try inbox.finish(claim)
      return staged
    } catch {
      try discard(staged)
      throw error
    }
  }

  /// Stages already encoded in-memory content without creating an intermediate source file.
  public func importData(
    _ data: Data, accountID: String, maximumBytes: Int64,
    progress: @escaping @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws -> StagedUploadFile {
    try await importData(
      data, accountID: accountID, maximumBytes: maximumBytes,
      checkAdmission: {}, progress: progress)
  }

  /// Rechecks the caller's admission at each boundary of a guarded in-memory import.
  public func importData(
    _ data: Data, accountID: String, maximumBytes: Int64,
    checkAdmission: @Sendable () throws -> Void,
    progress: @escaping @Sendable (Int64, Int64) async -> Void
  ) async throws -> StagedUploadFile {
    try Task.checkCancellation()
    try checkAdmission()
    let length = Int64(data.count)
    guard length <= maximumBytes else { throw UploadStagingError.sizeLimit }
    return try await stage(accountID: accountID, length: length) { destination in
      var copied = 0
      while copied < data.count {
        try Task.checkCancellation()
        try checkAdmission()
        let count = min(Self.chunkBytes, data.count - copied)
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
          try Self.write(
            UnsafeRawBufferPointer(rebasing: bytes[copied..<(copied + count)]),
            to: destination)
        }
        copied += count
        await progress(Int64(copied), length)
      }
      try checkAdmission()
    }
  }

  /// Stages a source such as an original photo resource whose length is known
  /// only after reading it. The producer may call the sink from a system callback.
  /// Emit ordered chunks and return after the final callback. Concurrent, late,
  /// or over-budget callbacks cannot publish a staged file.
  public func importStream(
    accountID: String, maximumBytes: Int64,
    produce: (@escaping @Sendable (Data) throws -> Void) async throws -> Void
  ) async throws -> StagedUploadFile {
    try Task.checkCancellation()
    guard maximumBytes > 0 else { throw UploadStagingError.sizeLimit }
    return try await stage(accountID: accountID, length: nil) { destination in
      let sink = StreamSink(descriptor: destination, maximumBytes: maximumBytes)
      defer { sink.close() }
      try await withTaskCancellationHandler {
        try await produce { try sink.append($0) }
      } onCancel: {
        sink.close()
      }
      try Task.checkCancellation()
      try sink.finish()
    }
  }

  private func stage(
    accountID: String, length: Int64?, fill: (Int32) async throws -> Void
  ) async throws -> StagedUploadFile {
    let account = try openAccount(accountID)
    defer { Darwin.close(account.descriptor) }
    var accountInfo = stat()
    guard Darwin.fstat(account.descriptor, &accountInfo) == 0 else {
      throw UploadStagingError.localStorage
    }
    let id = UUID()
    let (partial, final) = Self.stageNames(id)
    var destinationFD = Darwin.openat(
      account.descriptor, partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard destinationFD >= 0 else { throw UploadStagingError.localStorage }
    var published = false
    do {
      try Self.protect(
        account.url.appendingPathComponent(partial), descriptor: destinationFD, mode: 0o600)
      try await fill(destinationFD)
      try Task.checkCancellation()
      var written = stat()
      guard Darwin.fstat(destinationFD, &written) == 0, written.st_size >= 0 else {
        throw UploadStagingError.localStorage
      }
      if let length, written.st_size != length {
        throw UploadStagingError.sourceChanged
      }
      guard Darwin.fsync(destinationFD) == 0 else { throw UploadStagingError.localStorage }
      let closeResult = Darwin.close(destinationFD)
      destinationFD = -1
      guard closeResult == 0 else { throw UploadStagingError.localStorage }
      // Same-directory link atomically refuses replacement; unlink removes the private temporary name.
      guard Darwin.linkat(account.descriptor, partial, account.descriptor, final, 0) == 0 else {
        throw UploadStagingError.localStorage
      }
      published = true
      try Self.unlink(partial, in: account.descriptor)
      guard Darwin.fsync(account.descriptor) == 0 else { throw UploadStagingError.localStorage }
      try Task.checkCancellation()
      return StagedUploadFile(
        id: id, accountID: account.id, length: written.st_size,
        url: account.url.appendingPathComponent(final))
    } catch {
      let closeFailed = destinationFD >= 0 && Darwin.close(destinationFD) != 0
      let receipt = UploadStagingCleanupReceipt(
        id: id, accountID: account.id, published: published,
        wasCancelled: error is CancellationError || Task.isCancelled, root: root,
        accountDevice: accountInfo.st_dev, accountInode: accountInfo.st_ino)
      do {
        try Self.unlinkStage(receipt, in: account.descriptor)
      } catch {
        throw receipt
      }
      if closeFailed { throw UploadStagingError.cleanupFailed }
      throw error
    }
  }

  private final class StreamSink: Sendable {
    private struct State {
      var descriptor: Int32?
      var bytes: Int64 = 0
      var failure: UploadStagingError?
      var receiving = false
    }
    private let state: Mutex<State>
    private let maximumBytes: Int64

    init(descriptor: Int32, maximumBytes: Int64) {
      state = Mutex(State(descriptor: descriptor))
      self.maximumBytes = maximumBytes
    }

    func append(_ data: Data) throws {
      try state.withLock { state in
        guard state.descriptor != nil else { throw CancellationError() }
        if state.receiving {
          state.failure = .sourceChanged
          throw UploadStagingError.sourceChanged
        }
        state.receiving = true
      }
      defer { state.withLock { $0.receiving = false } }
      try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        var offset = 0
        repeat {
          let count = min(UploadStaging.chunkBytes, bytes.count - offset)
          try state.withLock { state in
            if let failure = state.failure { throw failure }
            guard let fd = state.descriptor else { throw CancellationError() }
            guard Int64(count) <= maximumBytes - state.bytes else {
              state.failure = .sizeLimit
              throw UploadStagingError.sizeLimit
            }
            do {
              try UploadStaging.write(
                UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)]), to: fd)
              state.bytes += Int64(count)
            } catch {
              state.failure = .localStorage
              throw error
            }
          }
          offset += count
        } while offset < bytes.count
      }
    }

    func close() { state.withLock { $0.descriptor = nil } }

    func finish() throws {
      try state.withLock { state in
        if let failure = state.failure { throw failure }
        guard state.descriptor != nil else { throw CancellationError() }
        guard !state.receiving else { throw UploadStagingError.sourceChanged }
        state.descriptor = nil
      }
    }
  }

  /// Discards only this staging root's exact opaque leaf. The caller owns upload outcome handling.
  public func discard(_ file: StagedUploadFile) throws {
    let account = try openAccount(file.accountID)
    defer { Darwin.close(account.descriptor) }
    let name = file.id.uuidString.lowercased() + ".upload"
    guard file.url == account.url.appendingPathComponent(name) else {
      throw UploadStagingError.invalidPath
    }
    try Self.unlink(name, in: account.descriptor)
    guard Darwin.fsync(account.descriptor) == 0 else { throw UploadStagingError.localStorage }
  }

  /// Retries deletion in the original staging directory. Missing names are already clean.
  public func retryCleanup(_ receipt: UploadStagingCleanupReceipt) throws {
    guard receipt.root == root else { throw UploadStagingError.invalidPath }
    guard
      let parent = try Self.openExistingDirectory(
        root.deletingLastPathComponent().path, in: AT_FDCWD)
    else { return }
    defer { Darwin.close(parent) }
    guard let rootFD = try Self.openExistingDirectory(root.lastPathComponent, in: parent) else {
      return
    }
    defer { Darwin.close(rootFD) }
    guard let account = try Self.openExistingDirectory(receipt.accountID, in: rootFD) else {
      return
    }
    defer { Darwin.close(account) }
    var info = stat()
    guard Darwin.fstat(account, &info) == 0 else { throw UploadStagingError.cleanupFailed }
    guard info.st_dev == receipt.accountDevice, info.st_ino == receipt.accountInode else {
      throw UploadStagingError.invalidPath
    }
    try Self.unlinkStage(receipt, in: account)
    guard Darwin.fsync(account) == 0 else { throw UploadStagingError.cleanupFailed }
  }

  /// Startup: retain only IDs admitted by the caller's journal. Account removal: retain none.
  /// Each call unlinks at most 128 owned leaves and never follows symlinks or descends directories.
  public func cleanupOrphans(accountID: String, retaining: Set<UUID> = []) throws
    -> UploadStagingCleanup
  {
    let account = try openAccount(accountID)
    defer { Darwin.close(account.descriptor) }
    let duplicate = Darwin.dup(account.descriptor)
    guard duplicate >= 0 else { throw UploadStagingError.cleanupFailed }
    guard let directory = Darwin.fdopendir(duplicate) else {
      Darwin.close(duplicate)
      throw UploadStagingError.cleanupFailed
    }
    defer { Darwin.closedir(directory) }
    let kept = Set(retaining.map { $0.uuidString.lowercased() + ".upload" })
    var removed = 0
    while true {
      errno = 0
      guard let entry = Darwin.readdir(directory) else {
        guard errno == 0 else { throw UploadStagingError.cleanupFailed }
        guard Darwin.fsync(account.descriptor) == 0 else { throw UploadStagingError.cleanupFailed }
        return UploadStagingCleanup(removed: removed, more: false)
      }
      let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
          String(validatingCString: $0)
        }
      }
      guard let name else { throw UploadStagingError.invalidPath }
      if name == "." || name == ".." { continue }
      guard Self.ownedName(name) else { throw UploadStagingError.invalidPath }
      var info = stat()
      guard Darwin.fstatat(account.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        throw UploadStagingError.cleanupFailed
      }
      guard info.st_mode & S_IFMT != S_IFDIR else { throw UploadStagingError.invalidPath }
      if !kept.contains(name) {
        try Self.unlink(name, in: account.descriptor)
        removed += 1
        if removed == Self.cleanupBatch {
          guard Darwin.fsync(account.descriptor) == 0 else {
            throw UploadStagingError.cleanupFailed
          }
          return UploadStagingCleanup(removed: removed, more: true)
        }
      }
    }
  }

  private func openAccount(_ accountID: String) throws -> (id: String, url: URL, descriptor: Int32)
  {
    guard let uuid = UUID(uuidString: accountID) else { throw UploadStagingError.invalidPath }
    let id = uuid.uuidString.lowercased()
    let parentFD = Darwin.open(
      root.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard parentFD >= 0 else { throw UploadStagingError.invalidPath }
    defer { Darwin.close(parentFD) }
    if Darwin.mkdirat(parentFD, root.lastPathComponent, mode_t(0o700)) != 0, errno != EEXIST {
      throw UploadStagingError.localStorage
    }
    let rootFD = Darwin.openat(
      parentFD, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard rootFD >= 0 else { throw UploadStagingError.invalidPath }
    defer { Darwin.close(rootFD) }
    try Self.protect(root, descriptor: rootFD, mode: 0o700)
    var excluded = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excluded.setResourceValues(values)
    // The root's own name belongs to its parent. Sync even an existing root so
    // retrying an interrupted first import also completes that directory entry.
    guard Darwin.fsync(parentFD) == 0 else { throw UploadStagingError.localStorage }
    if Darwin.mkdirat(rootFD, id, mode_t(0o700)) != 0, errno != EEXIST {
      throw UploadStagingError.localStorage
    }
    let accountFD = Darwin.openat(rootFD, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard accountFD >= 0 else { throw UploadStagingError.invalidPath }
    let url = root.appendingPathComponent(id, isDirectory: true)
    do {
      try Self.protect(url, descriptor: accountFD, mode: 0o700)
      guard Darwin.fsync(rootFD) == 0 else { throw UploadStagingError.localStorage }
    } catch {
      Darwin.close(accountFD)
      throw error
    }
    return (id, url, accountFD)
  }

  private static func protect(_ url: URL, descriptor: Int32, mode: mode_t) throws {
    guard Darwin.fchmod(descriptor, mode) == 0 else { throw UploadStagingError.localStorage }
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      } catch { throw UploadStagingError.localStorage }
    #endif
  }

  static func copyBackupFile(
    _ file: FolderBackupFile, root: URL, leaf: URL, to destination: Int32,
    checkAdmission: () throws -> Void = {}
  ) throws {
    try checkAdmission()
    guard let name = file.relativePath.last else { throw UploadStagingError.invalidSource }
    try file.relativePath.forEach(EndpointPolicy.validateName)
    var parent = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard parent >= 0 else { throw UploadStagingError.invalidSource }
    defer { Darwin.close(parent) }
    for component in file.relativePath.dropLast() {
      try Task.checkCancellation()
      let next = Darwin.openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      guard next >= 0 else { throw UploadStagingError.invalidSource }
      Darwin.close(parent)
      parent = next
    }
    let source = Darwin.openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard source >= 0 else { throw UploadStagingError.invalidSource }
    defer { Darwin.close(source) }
    let fingerprint = try SourceFingerprint(descriptor: source, path: leaf)
    let current = try leaf.resourceValues(
      forKeys: [.contentModificationDateKey, .isAliasFileKey, .isPackageKey])
    guard current.isAliasFile != true, current.isPackage != true,
      fingerprint.length == file.size, current.contentModificationDate == file.lastModified
    else { throw UploadStagingError.sourceChanged }
    var buffer = [UInt8](repeating: 0, count: chunkBytes)
    var copied: Int64 = 0
    while true {
      try checkAdmission()
      let count = try copyChunk(
        source: source, destination: destination, remaining: file.size - copied, buffer: &buffer)
      if count == 0 { break }
      copied += count
    }
    try checkAdmission()
    guard copied == file.size, try SourceFingerprint(descriptor: source, path: leaf) == fingerprint
    else { throw UploadStagingError.sourceChanged }
  }

  private static func copy(
    source: Int32, destination: Int32, expectedLength: Int64,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    var buffer = [UInt8](repeating: 0, count: chunkBytes)
    var copied: Int64 = 0
    while true {
      let count = try copyChunk(
        source: source, destination: destination, remaining: expectedLength - copied,
        buffer: &buffer)
      if count == 0 { break }
      copied += count
      await progress(copied, expectedLength)
    }
    guard copied == expectedLength else { throw UploadStagingError.sourceChanged }
  }

  private static func copyChunk(
    source: Int32, destination: Int32, remaining: Int64, buffer: inout [UInt8]
  ) throws -> Int64 {
    while true {
      try Task.checkCancellation()
      let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress!, $0.count) }
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw UploadStagingError.localStorage }
      guard Int64(count) <= remaining else { throw UploadStagingError.sourceChanged }
      try buffer.withUnsafeBytes { bytes in
        try write(UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: destination)
      }
      return Int64(count)
    }
  }

  private static func write(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
    guard let base = bytes.baseAddress else { return }
    var written = 0
    while written < bytes.count {
      try Task.checkCancellation()
      let result = Darwin.write(descriptor, base.advanced(by: written), bytes.count - written)
      if result < 0, errno == EINTR { continue }
      guard result > 0 else { throw UploadStagingError.localStorage }
      written += result
    }
  }

  private static func validateLocalURL(_ url: URL) throws {
    guard url.isFileURL, url.query == nil, url.fragment == nil, url.user == nil,
      url.password == nil,
      url.host == nil || url.host == "" || url.host == "localhost", !url.path.utf8.contains(0)
    else { throw UploadStagingError.invalidPath }
  }

  private static func ownedName(_ name: String) -> Bool {
    let identifier: String
    if name.hasPrefix("."), name.hasSuffix(".partial") {
      identifier = String(name.dropFirst().dropLast(8))
    } else if name.hasSuffix(".upload") {
      identifier = String(name.dropLast(7))
    } else {
      return false
    }
    guard let id = UUID(uuidString: identifier) else { return false }
    return identifier == id.uuidString.lowercased()
  }

  private static func unlink(_ name: String, in directory: Int32) throws {
    guard Darwin.unlinkat(directory, name, 0) == 0 || errno == ENOENT else {
      throw UploadStagingError.cleanupFailed
    }
  }

  private static func openExistingDirectory(_ name: String, in directory: Int32) throws -> Int32? {
    let descriptor = Darwin.openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    if descriptor >= 0 { return descriptor }
    if errno == ENOENT { return nil }
    throw UploadStagingError.cleanupFailed
  }

  private static func stageNames(_ id: UUID) -> (partial: String, final: String) {
    let stem = id.uuidString.lowercased()
    return ("." + stem + ".partial", stem + ".upload")
  }

  private static func unlinkStage(
    _ receipt: UploadStagingCleanupReceipt, in directory: Int32
  ) throws {
    let (partial, final) = stageNames(receipt.id)
    var failed = false
    for name in receipt.published ? [final, partial] : [partial] {
      do { try unlink(name, in: directory) } catch { failed = true }
    }
    if failed { throw UploadStagingError.cleanupFailed }
  }

  private struct SourceFingerprint: Equatable {
    let device: dev_t
    let inode: ino_t
    let length: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(descriptor: Int32, path: URL) throws {
      var opened = stat()
      var named = stat()
      guard Darwin.fstat(descriptor, &opened) == 0, Darwin.lstat(path.path, &named) == 0,
        opened.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
        opened.st_nlink == 1, named.st_nlink == 1, opened.st_size >= 0
      else { throw UploadStagingError.invalidSource }
      guard opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
        opened.st_size == named.st_size,
        opened.st_mtimespec.tv_sec == named.st_mtimespec.tv_sec,
        opened.st_mtimespec.tv_nsec == named.st_mtimespec.tv_nsec,
        opened.st_ctimespec.tv_sec == named.st_ctimespec.tv_sec,
        opened.st_ctimespec.tv_nsec == named.st_ctimespec.tv_nsec
      else { throw UploadStagingError.sourceChanged }
      device = opened.st_dev
      inode = opened.st_ino
      length = opened.st_size
      modifiedSeconds = opened.st_mtimespec.tv_sec
      modifiedNanoseconds = opened.st_mtimespec.tv_nsec
      changedSeconds = opened.st_ctimespec.tv_sec
      changedNanoseconds = opened.st_ctimespec.tv_nsec
    }
  }
}
