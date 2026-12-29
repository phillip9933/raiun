import CryptoKit
import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Private storage for one reviewed set of ordinary copies. Both App Group
/// processes must use this store for publication, reads and explicit retirement.
struct FilesSnapshot: Sendable {
  struct Entry: Codable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let size: Int64
    let digest: Data
  }

  enum Failure: Error, Equatable {
    case busy, unavailable, occupied, staleDomain, invalidName, invalidSnapshot, limitExceeded
  }

  private struct Selection: Codable {
    let domain: UUID
    let manifestDigest: Data
  }

  private struct Manifest: Codable {
    let version: Int
    let entries: [Entry]
  }

  private static let directory = "RaiunFilesSnapshot"
  private static let active = "active"
  private static let staging = "staging"
  private static let retired = "retired"
  private static let selectionFile = "selection.json"
  private static let manifestFile = "manifest.json"
  private static let maximumCount = 20
  private static let maximumFileBytes = 16 * 1_024 * 1_024
  private static let maximumTotalBytes = 128 * 1_024 * 1_024
  private static let maximumMetadataBytes = 64 * 1_024
  private static let openFlags = O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
  private let container: URL

  init(root: URL) {
    container = root
  }

  func publish(files: [(name: String, bytes: Data)]) throws -> UUID {
    try Self.validateNames(files.map(\.name))
    try Self.validateSizes(files.map { Int64($0.bytes.count) })
    return try withStore(exclusive: true, create: true) { store in
      if let active = try Self.child(store, named: Self.active, flags: O_RDONLY | O_DIRECTORY) {
        _ = close(active)
        throw Failure.occupied
      }
      try removeGeneration(Self.staging, in: store)
      try removeGeneration(Self.retired, in: store)
      guard mkdirat(store, Self.staging, 0o700) == 0,
        let stage = try Self.child(store, named: Self.staging, flags: O_RDONLY | O_DIRECTORY)
      else { throw Failure.unavailable }
      defer { _ = close(stage) }
      let stagedURL = storageURL.appendingPathComponent(Self.staging, isDirectory: true)
      do {
        try configureProtection(stage, url: stagedURL)
        let selection = try writeGeneration(files, to: stage, at: stagedURL)
        // The rename publishes the whole generation in one step.
        try verifyStore(store)
        try Self.requireSame(stage, at: store, named: Self.staging)
        try Self.syncDirectory(stage)
        try Task.checkCancellation()
        try Self.moveExclusive(store, from: Self.staging, to: Self.active)
        do {
          try Self.syncDirectory(store)
        } catch {
          try Self.moveExclusive(store, from: Self.active, to: Self.staging)
          throw error
        }
        return selection.domain
      } catch {
        // The staging name cannot refer to an admitted generation. A failed
        // cleanup remains recoverable on the next exclusive transaction.
        try? removeGeneration(Self.staging, in: store)
        throw error
      }
    }.required()
  }

  func currentDomain() throws -> UUID? {
    try withActive { directory, url in
      try selection(in: directory, at: url).domain
    }
  }

  func entries(domain: UUID) throws -> [Entry] {
    try withActive { directory, url in
      try manifest(in: directory, at: url, domain: domain)
    }.required(.staleDomain)
  }

  func read(domain: UUID, id: UUID) throws -> Data {
    try withActive { directory, url in
      let entries = try manifest(in: directory, at: url, domain: domain)
      guard let entry = entries.first(where: { $0.id == id }) else { throw Failure.staleDomain }
      let bytes = try readProtected(
        id.uuidString, from: directory, at: url, maximum: Self.maximumFileBytes,
        expected: Int(entry.size))
      guard Self.digest(bytes) == entry.digest else { throw Failure.invalidSnapshot }
      return bytes
    }.required(.staleDomain)
  }

  /// Hold read admission through a synchronous delivery to File Provider.
  /// The caller must prepare and verify any staged content before this callback.
  func deliver<T>(domain: UUID, _ delivery: () throws -> T) throws -> T {
    let delivered =
      try withStore(exclusive: false, create: false) { store in
        try withGeneration(Self.active, in: store) { directory, url in
          guard try selection(in: directory, at: url).domain == domain else {
            throw Failure.staleDomain
          }
          try verifyStore(store)
          try Self.requireSame(directory, at: store, named: Self.active)
          try Task.checkCancellation()
          return try delivery()
        }
      } ?? nil
    return try delivered.required(.staleDomain)
  }

  func retire(domain: UUID) throws {
    let removed = try withStore(exclusive: true, create: false) { store in
      let withdrawn =
        try withGeneration(Self.active, in: store) { directory, url in
          guard try selection(in: directory, at: url).domain == domain else {
            throw Failure.staleDomain
          }
          try removeGeneration(Self.retired, in: store)
          try verifyStore(store)
          try Self.requireSame(directory, at: store, named: Self.active)
          // Withdraw admission before removing any bytes. If removing a member
          // fails, subsequent reads still see no active generation.
          try Self.moveExclusive(store, from: Self.active, to: Self.retired)
          try Self.syncDirectory(store)
          return true
        } ?? false
      return try withGeneration(Self.retired, in: store) { directory, url in
        guard try selection(in: directory, at: url).domain == domain else {
          throw Failure.staleDomain
        }
        try removeGeneration(Self.retired, in: store)
        try Self.syncDirectory(store)
        return true
      } ?? withdrawn
    }
    guard removed == true else { throw Failure.staleDomain }
  }

  private var storageURL: URL {
    var base = container
    #if os(iOS)
      if base.path.hasPrefix("/var/") { base = URL(fileURLWithPath: "/private" + base.path) }
    #endif
    return base.appendingPathComponent(Self.directory, isDirectory: true)
  }

  private func withActive<T>(_ body: (Int32, URL) throws -> T) throws -> T? {
    try withStore(exclusive: false, create: false) { store in
      try withGeneration(Self.active, in: store) { directory, url in
        let value = try body(directory, url)
        try verifyProtection(directory, url: url)
        try Self.requireSame(directory, at: store, named: Self.active)
        try verifyStore(store)
        return value
      }
    } ?? nil
  }

  private func withGeneration<T>(
    _ name: String, in root: Int32, _ body: (Int32, URL) throws -> T
  ) throws -> T? {
    guard let fd = try Self.child(root, named: name, flags: O_RDONLY | O_DIRECTORY)
    else { return nil }
    defer { _ = close(fd) }
    let url = storageURL.appendingPathComponent(name, isDirectory: true)
    try verifyProtection(fd, url: url)
    return try body(fd, url)
  }

  private func withStore<T>(exclusive: Bool, create: Bool, _ body: (Int32) throws -> T) throws -> T?
  {
    guard let fd = try openStore(create: create) else { return nil }
    defer { _ = close(fd) }
    // Lock the directory inode, so there is no separate lock file to replace.
    if flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
      throw errno == EWOULDBLOCK ? Failure.busy : Failure.unavailable
    }
    defer { _ = flock(fd, LOCK_UN) }
    try verifyStore(fd)
    if create { try configureProtection(fd, url: storageURL) }
    try verifyProtection(fd, url: storageURL)
    return try body(fd)
  }

  private func openStore(create: Bool) throws -> Int32? {
    guard container.isFileURL, container.host == nil || container.host == "",
      container.path.hasPrefix("/"), !container.path.utf8.contains(0)
    else { throw Failure.unavailable }
    let names = storageURL.path.split(separator: "/").map(String.init)
    guard names.count >= 2, !names.contains("."), !names.contains("..")
    else { throw Failure.unavailable }
    var parent = open("/", O_RDONLY | O_DIRECTORY | Self.openFlags)
    guard parent >= 0 else { throw Failure.unavailable }
    defer { _ = close(parent) }
    for name in names.dropLast() {
      guard let next = try Self.child(parent, named: name, flags: O_RDONLY | O_DIRECTORY)
      else { throw Failure.unavailable }
      _ = close(parent)
      parent = next
    }
    if create, mkdirat(parent, Self.directory, 0o700) != 0, errno != EEXIST {
      throw Failure.unavailable
    }
    return try Self.child(parent, named: Self.directory, flags: O_RDONLY | O_DIRECTORY)
  }

  private func verifyStore(_ fd: Int32) throws {
    guard let current = try openStore(create: false) else { throw Failure.unavailable }
    defer { _ = close(current) }
    let info = try Self.info(fd)
    guard Self.sameIdentity(info, try Self.info(current)), info.st_uid == geteuid(),
      info.st_mode & 0o077 == 0
    else { throw Failure.unavailable }
  }

  private func writeGeneration(
    _ files: [(name: String, bytes: Data)], to directory: Int32, at url: URL
  ) throws -> Selection {
    var entries: [Entry] = []
    for file in files {
      try Task.checkCancellation()
      let item = Entry(
        id: UUID(), name: file.name, size: Int64(file.bytes.count), digest: Self.digest(file.bytes))
      try writeProtected(file.bytes, as: item.id.uuidString, to: directory, at: url)
      let checked = try readProtected(
        item.id.uuidString, from: directory, at: url, maximum: Self.maximumFileBytes,
        expected: file.bytes.count)
      guard Self.digest(checked) == item.digest else { throw Failure.invalidSnapshot }
      entries.append(item)
    }
    let manifestBytes = try Self.encode(Manifest(version: 1, entries: entries))
    guard manifestBytes.count <= Self.maximumMetadataBytes else { throw Failure.limitExceeded }
    let selection = Selection(domain: UUID(), manifestDigest: Self.digest(manifestBytes))
    try writeProtected(manifestBytes, as: Self.manifestFile, to: directory, at: url)
    try writeProtected(try Self.encode(selection), as: Self.selectionFile, to: directory, at: url)
    // Reopen through the same check that readers use before making it visible.
    _ = try manifest(in: directory, at: url, domain: selection.domain)
    return selection
  }

  private func selection(in directory: Int32, at url: URL) throws -> Selection {
    let bytes = try readProtected(Self.selectionFile, from: directory, at: url, maximum: 512)
    let selection = try Self.decode(Selection.self, bytes: bytes)
    guard selection.manifestDigest.count == 32 else { throw Failure.invalidSnapshot }
    return selection
  }

  private func manifest(in directory: Int32, at url: URL, domain: UUID) throws -> [Entry] {
    let selection = try selection(in: directory, at: url)
    guard selection.domain == domain else { throw Failure.staleDomain }
    let bytes = try readProtected(
      Self.manifestFile, from: directory, at: url, maximum: Self.maximumMetadataBytes)
    guard Self.digest(bytes) == selection.manifestDigest else { throw Failure.invalidSnapshot }
    let manifest = try Self.decode(Manifest.self, bytes: bytes)
    let entries = manifest.entries
    guard manifest.version == 1, Set(entries.map(\.id)).count == entries.count,
      entries.allSatisfy({ $0.digest.count == 32 })
    else { throw Failure.invalidSnapshot }
    try Self.validateNames(entries.map(\.name))
    try Self.validateSizes(entries.map(\.size))
    return entries
  }

  private func writeProtected(
    _ bytes: Data, as name: String, to directory: Int32, at url: URL
  ) throws {
    let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | Self.openFlags, 0o600)
    guard fd >= 0 else { throw Failure.unavailable }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    try configureProtection(fd, url: url.appendingPathComponent(name))
    try Self.requireSame(fd, at: directory, named: name)
    try handle.write(contentsOf: bytes)
    try handle.synchronize()
    try Self.requireSame(fd, at: directory, named: name)
  }

  private func readProtected(
    _ name: String, from directory: Int32, at url: URL, maximum: Int, expected: Int? = nil
  ) throws -> Data {
    guard let fd = try Self.child(directory, named: name, flags: O_RDONLY) else {
      throw Failure.invalidSnapshot
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    let before = try Self.info(fd)
    guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
      before.st_uid == geteuid(), before.st_mode & 0o077 == 0,
      (0...Int64(maximum)).contains(Int64(before.st_size)),
      expected.map({ Int64($0) == Int64(before.st_size) }) ?? true
    else { throw Failure.invalidSnapshot }
    let path = url.appendingPathComponent(name)
    try verifyProtection(fd, url: path)
    let size = Int(before.st_size)
    var bytes = Data()
    bytes.reserveCapacity(size)
    while bytes.count < size {
      try Task.checkCancellation()
      guard let chunk = try handle.read(upToCount: min(size - bytes.count, 64 * 1_024)),
        !chunk.isEmpty
      else { throw Failure.invalidSnapshot }
      bytes.append(chunk)
    }
    let after = try Self.info(fd)
    guard try handle.read(upToCount: 1)?.isEmpty != false,
      Self.sameIdentity(before, after), before.st_size == after.st_size,
      Self.changeStamp(before) == Self.changeStamp(after)
    else { throw Failure.invalidSnapshot }
    try verifyProtection(fd, url: path)
    try Self.requireSame(fd, at: directory, named: name)
    try Task.checkCancellation()
    return bytes
  }

  private func configureProtection(_ fd: Int32, url: URL) throws {
    try Self.requireSame(fd, at: url)
    #if os(iOS)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      var path = url
      var resources = URLResourceValues()
      resources.isExcludedFromBackup = true
      try path.setResourceValues(resources)
    #endif
    try verifyProtection(fd, url: url)
  }

  private func verifyProtection(_ fd: Int32, url: URL) throws {
    try Self.requireSame(fd, at: url)
    #if os(iOS)
      let protection = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]
      guard
        protection as? FileProtectionType == .complete
          || protection as? String == FileProtectionType.complete.rawValue,
        try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
      else { throw Failure.unavailable }
      try Self.requireSame(fd, at: url)
    #endif
  }

  private func removeGeneration(_ name: String, in store: Int32) throws {
    guard let fd = try Self.child(store, named: name, flags: O_RDONLY | O_DIRECTORY) else { return }
    defer { _ = close(fd) }
    let duplicate = dup(fd)
    guard duplicate >= 0 else { throw Failure.unavailable }
    guard let stream = fdopendir(duplicate) else {
      _ = close(duplicate)
      throw Failure.unavailable
    }
    defer { _ = closedir(stream) }
    var removable: [String] = []
    while true {
      errno = 0
      guard let record = readdir(stream) else {
        guard errno == 0 else { throw Failure.unavailable }
        break
      }
      let capacity = MemoryLayout.size(ofValue: record.pointee.d_name)
      let leaf = withUnsafePointer(to: &record.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
      }
      if leaf == "." || leaf == ".." { continue }
      guard removable.count < Self.maximumCount + 2,
        leaf == Self.selectionFile || leaf == Self.manifestFile
          || UUID(uuidString: leaf)?.uuidString == leaf
      else { throw Failure.invalidSnapshot }
      removable.append(leaf)
    }
    // Do not follow or recurse through any member, including a replaced symlink.
    for leaf in removable where leaf != Self.selectionFile {
      guard unlinkat(fd, leaf, 0) == 0 else { throw Failure.unavailable }
    }
    // Keep the domain available for targeted cleanup if removing a copy fails.
    if removable.contains(Self.selectionFile), unlinkat(fd, Self.selectionFile, 0) != 0 {
      throw Failure.unavailable
    }
    try Self.requireSame(fd, at: store, named: name)
    guard unlinkat(store, name, AT_REMOVEDIR) == 0 else { throw Failure.unavailable }
  }

  private static func validateNames(_ names: [String]) throws {
    guard names.count <= maximumCount else { throw Failure.limitExceeded }
    var keys = Set<String>()
    for name in names {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", name.utf8.count <= 255,
        !name.contains("/"), !name.contains("\\"), !name.contains(":"),
        !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
        keys.insert(
          name.precomposedStringWithCanonicalMapping.folding(
            options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        ).inserted
      else { throw Failure.invalidName }
    }
  }

  private static func validateSizes(_ sizes: [Int64]) throws {
    guard sizes.count <= maximumCount,
      sizes.allSatisfy({ (0...Int64(maximumFileBytes)).contains($0) }),
      sizes.reduce(0, +) <= Int64(maximumTotalBytes)
    else { throw Failure.limitExceeded }
  }

  private static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

  private static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }

  private static func decode<T: Codable>(_ type: T.Type, bytes: Data) throws -> T {
    let value = try JSONDecoder().decode(type, from: bytes)
    guard try encode(value) == bytes else { throw Failure.invalidSnapshot }
    return value
  }

  private static func child(_ fd: Int32, named name: String, flags: Int32) throws -> Int32? {
    let child = openat(fd, name, flags | openFlags)
    if child >= 0 { return child }
    if errno == ENOENT { return nil }
    throw Failure.unavailable
  }

  private static func info(_ fd: Int32) throws -> stat {
    var value = stat()
    guard fstat(fd, &value) == 0 else { throw Failure.unavailable }
    return value
  }

  private static func requireSame(_ fd: Int32, at directory: Int32, named name: String) throws {
    var named = stat()
    guard fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
      sameIdentity(named, try info(fd))
    else { throw Failure.unavailable }
  }

  private static func requireSame(_ fd: Int32, at url: URL) throws {
    try requireSame(fd, at: AT_FDCWD, named: url.path)
  }

  private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode
  }

  private static func changeStamp(_ value: stat) -> (Int, Int, Int, Int) {
    #if canImport(Darwin)
      (
        value.st_mtimespec.tv_sec, value.st_mtimespec.tv_nsec, value.st_ctimespec.tv_sec,
        value.st_ctimespec.tv_nsec
      )
    #else
      (value.st_mtim.tv_sec, value.st_mtim.tv_nsec, value.st_ctim.tv_sec, value.st_ctim.tv_nsec)
    #endif
  }

  private static func syncDirectory(_ fd: Int32) throws {
    guard fsync(fd) == 0 else { throw Failure.unavailable }
  }

  private static func moveExclusive(_ fd: Int32, from: String, to: String) throws {
    #if canImport(Darwin)
      guard renameatx_np(fd, from, fd, to, UInt32(RENAME_EXCL)) == 0 else {
        throw Failure.unavailable
      }
    #else
      // The portable test lane uses the same exclusive directory lock.
      var target = stat()
      guard fstatat(fd, to, &target, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
        renameat(fd, from, fd, to) == 0
      else { throw Failure.unavailable }
    #endif
  }
}

extension Optional {
  fileprivate func required(_ failure: FilesSnapshot.Failure = .unavailable) throws -> Wrapped {
    guard let value = self else { throw failure }
    return value
  }
}
