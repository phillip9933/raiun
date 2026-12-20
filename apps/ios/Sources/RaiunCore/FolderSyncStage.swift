import CryptoKit
import Darwin
import Foundation

/// Process-private scratch file. Only a complete, sealed stage can leave the
/// transfer code. Never put the provider's name or account in its path.
public final class FolderSyncStage: @unchecked Sendable {
  public let size: Int64
  private static let prefix = ".raiun-folder-sync-"
  private static let scratch: URL = {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    // One sweep per process before any stage is allocated. App extensions
    // have their own temporary directories.
    #if os(iOS)
      if let entries = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: nil,
        options: [.skipsSubdirectoryDescendants])
      {
        for case let entry as URL in entries {
          let name = entry.lastPathComponent
          guard name.hasPrefix(prefix),
            UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
          else { continue }
          var info = stat()
          if lstat(entry.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
            _ = unlink(entry.path)
          }
        }
      }
    #endif
    return directory
  }()

  private let url: URL
  private let file: FileHandle
  private let lock = NSLock()
  private var hash = SHA256()
  private var count: Int64 = 0
  private var snapshot: UploadSource?
  private var version: FolderSyncDecision.Local?
  private var removed = false

  public convenience init(expectedSize: Int64) throws {
    try self.init(expectedSize: expectedSize, directory: Self.scratch)
  }

  init(expectedSize: Int64, directory: URL) throws {
    try Task.checkCancellation()
    let space = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
    guard expectedSize >= 0, let available = space[.systemFreeSize] as? NSNumber,
      expectedSize <= available.int64Value - 16 * 1024 * 1024
    else { throw FileDownloadError.localStorage }
    size = expectedSize
    url = directory.appendingPathComponent(Self.prefix + UUID().uuidString)
    let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw FileDownloadError.localStorage }
    file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      } catch {
        try discard()
        throw error
      }
    #endif
  }

  deinit { try? discard() }

  private func owned() throws -> stat {
    var handle = stat()
    var path = stat()
    guard !removed, fstat(file.fileDescriptor, &handle) == 0, lstat(url.path, &path) == 0,
      handle.st_mode & S_IFMT == S_IFREG, handle.st_nlink == 1,
      handle.st_dev == path.st_dev, handle.st_ino == path.st_ino
    else { throw FileDownloadError.localStorage }
    return handle
  }

  public func append(_ chunk: Data) throws {
    try lock.withLock {
      try Task.checkCancellation()
      guard !removed, version == nil, chunk.count <= 65_536, chunk.count <= size - count
      else { throw FileDownloadError.sizeMismatch }
      try file.write(contentsOf: chunk)
      hash.update(data: chunk)
      count += Int64(chunk.count)
    }
  }

  private static func digest(_ hash: SHA256, size: Int64) throws -> FolderSyncDecision.Local {
    let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard let local = FolderSyncDecision.Local(sha256: hex, size: size) else {
      throw FileDownloadError.localStorage
    }
    return local
  }

  @discardableResult
  public func seal() throws -> FolderSyncDecision.Local {
    try lock.withLock {
      try Task.checkCancellation()
      guard version == nil, count == size, try owned().st_size == size else {
        throw FileDownloadError.sizeMismatch
      }
      try file.synchronize()
      snapshot = try UploadSource(url, expectedLength: size)
      let result = try Self.digest(hash, size: size)
      version = result
      return result
    }
  }

  private func sealed() throws -> FolderSyncDecision.Local {
    try Task.checkCancellation()
    guard let version, let snapshot, try owned().st_size == size else {
      throw FileDownloadError.localStorage
    }
    try snapshot.verify()
    return version
  }

  public func fingerprint() throws -> FolderSyncDecision.Local {
    try lock.withLock { try sealed() }
  }

  func uploadURL() throws -> URL {
    try lock.withLock {
      _ = try sealed()
      return url
    }
  }

  /// The consumer writes only to a private partial file until this call succeeds.
  public func read(requireCurrent: () throws -> Void, consume: (Data) throws -> Void) throws {
    try lock.withLock {
      let expected = try sealed()
      try requireCurrent()
      try file.seek(toOffset: 0)
      var verifier = SHA256()
      var remaining = size
      while remaining > 0 {
        try Task.checkCancellation()
        try requireCurrent()
        guard let data = try file.read(upToCount: Int(min(remaining, 65_536))), !data.isEmpty else {
          throw FileDownloadError.sizeMismatch
        }
        verifier.update(data: data)
        try consume(data)
        remaining -= Int64(data.count)
      }
      try requireCurrent()
      guard try sealed() == expected, try Self.digest(verifier, size: size) == expected else {
        throw FileDownloadError.versionMismatch
      }
    }
  }

  public func discard() throws {
    try lock.withLock {
      guard !removed else { return }
      _ = try owned()
      guard unlink(url.path) == 0 else { throw FileDownloadError.cleanupFailed }
      removed = true
      try file.close()
    }
  }
}
