import Darwin
import Foundation

// Private, bounded descriptor-based storage for Recents only. The caller owns
// the private root and serializes operations; no concurrent hostile writer is assumed.
struct RecentFilesDisk: Sendable {
  static let maximumBytes = 4 * 1_024 * 1_024
  private static let payload = "recents.json"
  private static let pending = "recents.json.pending"
  private static let removed = "removed"
  private let root: URL

  init(root: URL) throws {
    guard root.isFileURL, root.host == nil || root.host == "" || root.host == "localhost",
      root.query == nil, root.fragment == nil, root.path != "/", !root.lastPathComponent.isEmpty
    else { throw RecentFilesStoreError.invalidPath }
    let canonical = root.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
    guard canonical.path != "/", !canonical.lastPathComponent.isEmpty else {
      throw RecentFilesStoreError.invalidPath
    }
    self.root = canonical
  }

  func removeAccount(accountID: String) throws {
    try withAccount(accountID) { descriptor, url in
      let exists = try isRemoved(in: descriptor)
      let flags = O_WRONLY | O_NOFOLLOW | O_NONBLOCK | (exists ? 0 : O_CREAT | O_EXCL)
      let marker = Darwin.openat(descriptor, Self.removed, flags, mode_t(0o600))
      guard marker >= 0 else { throw RecentFilesStoreError.storage }
      defer { Darwin.close(marker) }
      try Self.protect(url.appendingPathComponent(Self.removed), descriptor: marker, mode: 0o600)
      guard Darwin.fsync(marker) == 0, Darwin.fsync(descriptor) == 0 else {
        throw RecentFilesStoreError.storage
      }
      try discardPayloads(in: descriptor)
    }
  }

  func withAccount<Value>(_ id: String, _ operation: (Int32, URL) throws -> Value) throws
    -> Value
  {
    guard let uuid = UUID(uuidString: id) else { throw RecentFilesStoreError.invalidPath }
    let parent = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard parent >= 0 else { throw RecentFilesStoreError.invalidPath }
    defer { Darwin.close(parent) }
    let recentsURL = root.appendingPathComponent("Recents", isDirectory: true)
    let recents = try directory("Recents", in: parent, url: recentsURL)
    defer { Darwin.close(recents) }
    guard Darwin.fsync(parent) == 0 else { throw RecentFilesStoreError.storage }
    let accountURL = recentsURL.appendingPathComponent(
      uuid.uuidString.lowercased(), isDirectory: true)
    let account = try directory(uuid.uuidString.lowercased(), in: recents, url: accountURL)
    defer { Darwin.close(account) }
    guard Darwin.fsync(recents) == 0 else { throw RecentFilesStoreError.storage }
    return try operation(account, accountURL)
  }

  private func directory(_ name: String, in parent: Int32, url: URL) throws -> Int32 {
    guard Darwin.mkdirat(parent, name, mode_t(0o700)) == 0 || errno == EEXIST else {
      throw RecentFilesStoreError.storage
    }
    let descriptor = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw RecentFilesStoreError.invalidPath }
    do {
      try Self.protect(url, descriptor: descriptor, mode: 0o700)
      var excluded = url
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try excluded.setResourceValues(values)
      return descriptor
    } catch {
      Darwin.close(descriptor)
      if let failure = error as? RecentFilesStoreError { throw failure }
      throw RecentFilesStoreError.storage
    }
  }

  private static func protect(_ url: URL, descriptor: Int32, mode: mode_t) throws {
    guard Darwin.fchmod(descriptor, mode) == 0 else { throw RecentFilesStoreError.storage }
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      } catch { throw RecentFilesStoreError.storage }
    #endif
  }

  private func information(_ name: String, in directory: Int32) throws -> stat? {
    var value = stat()
    guard Darwin.fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw RecentFilesStoreError.storage
    }
    guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
      value.st_mode & 0o777 == 0o600, value.st_size >= 0
    else { throw RecentFilesStoreError.invalidPath }
    return value
  }

  func isRemoved(in directory: Int32) throws -> Bool {
    guard let marker = try information(Self.removed, in: directory) else { return false }
    guard marker.st_size == 0 else { throw RecentFilesStoreError.invalidStore }
    return true
  }

  func readLeaf(_ name: String, in directory: Int32) throws -> Data? {
    guard let original = try information(name, in: directory) else { return nil }
    guard original.st_size <= Self.maximumBytes else { throw RecentFilesStoreError.sizeLimit }
    let file = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard file >= 0 else { throw RecentFilesStoreError.invalidPath }
    defer { Darwin.close(file) }
    var opened = stat()
    guard Darwin.fstat(file, &opened) == 0, Self.sameFile(original, opened) else {
      throw RecentFilesStoreError.invalidPath
    }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
      try Task.checkCancellation()
      let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress!, $0.count) }
      if count < 0 {
        if errno == EINTR { continue }
        throw RecentFilesStoreError.storage
      }
      if count == 0 { break }
      guard result.count <= Self.maximumBytes - count else {
        throw RecentFilesStoreError.sizeLimit
      }
      result.append(contentsOf: buffer.prefix(count))
    }
    guard let named = try information(name, in: directory),
      Darwin.fstat(file, &opened) == 0, Self.sameFile(original, opened),
      Self.sameFile(original, named),
      Int64(result.count) == original.st_size
    else { throw RecentFilesStoreError.invalidPath }
    return result
  }

  private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
      && rhs.st_mode & S_IFMT == S_IFREG && rhs.st_nlink == 1
      && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
      && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
      && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
      && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
  }

  func replace(_ data: Data, in directory: Int32, accountURL: URL) throws {
    _ = try information(Self.payload, in: directory)
    try discardPending(in: directory)
    let file = Darwin.openat(
      directory, Self.pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard file >= 0 else { throw RecentFilesStoreError.storage }
    var published = false
    defer {
      Darwin.close(file)
      if !published { _ = Darwin.unlinkat(directory, Self.pending, 0) }
    }
    try Self.protect(accountURL.appendingPathComponent(Self.pending), descriptor: file, mode: 0o600)
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try Task.checkCancellation()
        let count = Darwin.write(
          file, bytes.baseAddress!.advanced(by: offset), min(65_536, bytes.count - offset))
        if count < 0 {
          if errno == EINTR { continue }
          throw RecentFilesStoreError.storage
        }
        guard count > 0 else { throw RecentFilesStoreError.storage }
        offset += count
      }
    }
    guard Darwin.fsync(file) == 0 else { throw RecentFilesStoreError.storage }
    try Task.checkCancellation()
    guard try !isRemoved(in: directory) else { throw RecentFilesStoreError.accountRemoved }
    guard Darwin.renameat(directory, Self.pending, directory, Self.payload) == 0 else {
      throw RecentFilesStoreError.storage
    }
    published = true
    guard Darwin.fsync(directory) == 0 else { throw RecentFilesStoreError.storage }
  }

  func discardPending(in directory: Int32) throws {
    if try information(Self.pending, in: directory) != nil {
      guard Darwin.unlinkat(directory, Self.pending, 0) == 0,
        Darwin.fsync(directory) == 0
      else { throw RecentFilesStoreError.storage }
    }
  }

  func discardPayloads(in directory: Int32) throws {
    for name in [Self.payload, Self.pending] {
      if try information(name, in: directory) != nil {
        guard Darwin.unlinkat(directory, name, 0) == 0 else {
          throw RecentFilesStoreError.storage
        }
      }
    }
    guard Darwin.fsync(directory) == 0 else { throw RecentFilesStoreError.storage }
  }
}
