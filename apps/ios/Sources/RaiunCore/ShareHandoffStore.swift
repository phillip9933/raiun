import Darwin
import Foundation

public enum ShareHandoffError: Error, Equatable, Sendable {
  case invalidRoot, invalidSource, invalidName, sizeLimit, changedFile, unavailable, storage
  case publicationUncertain(UUID)
  case claimedOrUncertain(UUID)
  case cleanupRequired(UUID)
}

public struct ShareHandoffMetadata: Sendable {
  public let id: UUID
  public let filename: String
  public let length: Int64
}

/// Caller-authorized private App Group leaf only. No container discovery, accounts or credentials.
/// The caller grants source access for the entire synchronous publish call. Trusted group members
/// must not replace the root or mutate owned leaves. Metadata checks do not defeat a hostile writer.
public struct ShareHandoffStore: Sendable {
  public static let maximumPayloadBytes: Int64 = 64 * 1_024 * 1_024
  private static let maximumScannedLeaves = 128
  private static let magic = Data("RaiunSH1".utf8)
  private let root: URL
  private let rootIdentity: Identity

  public init(privateRoot: URL) throws {
    try Self.local(privateRoot)
    guard privateRoot.path != "/" else { throw ShareHandoffError.invalidRoot }
    let descriptor = try Self.directory(privateRoot)
    defer { Darwin.close(descriptor) }
    var info = stat()
    guard Darwin.fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
      info.st_mode & 0o777 == 0o700
    else { throw ShareHandoffError.invalidRoot }
    root = privateRoot
    rootIdentity = Identity(info)
    try Self.protect(privateRoot, descriptor: descriptor, mode: 0o700)
    var excluded = privateRoot
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    do { try excluded.setResourceValues(values) } catch { throw ShareHandoffError.storage }
    try verifyRoot(descriptor)
  }

  /// An inventory of published handoffs for explicit in-app review.
  /// Enumeration neither claims staged files nor makes their payloads accessible.
  public func pending() throws -> [ShareHandoffMetadata] {
    let directory = try openRoot()
    defer { Darwin.close(directory) }
    let scanFD = Darwin.dup(directory)
    guard scanFD >= 0 else { throw ShareHandoffError.storage }
    guard let scan = Darwin.fdopendir(scanFD) else {
      Darwin.close(scanFD)
      throw ShareHandoffError.storage
    }
    defer { Darwin.closedir(scan) }
    var visited = 0
    var pending: [ShareHandoffMetadata] = []
    while true {
      try Task.checkCancellation()
      errno = 0
      guard let entry = Darwin.readdir(scan) else {
        guard errno == 0 else { throw ShareHandoffError.storage }
        break
      }
      let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
          String(validatingCString: $0)
        }
      }
      guard let name else { throw ShareHandoffError.storage }
      if name == "." || name == ".." { continue }
      visited += 1
      guard visited <= Self.maximumScannedLeaves else { throw ShareHandoffError.sizeLimit }
      guard name.hasSuffix(".ready") else { continue }
      guard let id = UUID(uuidString: String(name.dropLast(6))), name == leaf(id, phase: "ready")
      else { throw ShareHandoffError.invalidSource }
      if let item = try pendingRecord(id, name: name, in: directory) { pending.append(item) }
    }
    try verifyRoot(directory)
    return pending.sorted { $0.id.uuidString < $1.id.uuidString }
  }

  private func pendingRecord(_ id: UUID, name: String, in directory: Int32) throws
    -> ShareHandoffMetadata?
  {
    let fd = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    if fd < 0, errno == ENOENT { return nil }
    guard fd >= 0 else { throw ShareHandoffError.invalidSource }
    defer { Darwin.close(fd) }
    let snapshot = try Self.fingerprint(fd, parent: directory, name: name)
    try Self.requirePrivate(fd, path: root.appendingPathComponent(name).path)
    let item = try Self.readRecord(id, from: fd, size: snapshot.size)
    guard try Self.fingerprint(fd, parent: directory, name: name) == snapshot else {
      throw ShareHandoffError.changedFile
    }
    return item
  }

  /// Call inside loadFileRepresentation's callback, before its temporary URL expires. No await.
  /// Cancellation before publication rolls back. After publication it cannot retract a consumer.
  public func publish(
    source: URL, filename: String,
    checkCancellation: () throws -> Void = { try Task.checkCancellation() }
  ) throws -> UUID {
    try checkCancellation()
    try Self.name(filename)
    try Self.local(source)
    let input = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard input >= 0 else { throw ShareHandoffError.invalidSource }
    defer { Darwin.close(input) }
    let original = try Self.fingerprint(input, path: source.path)
    guard original.size <= Self.maximumPayloadBytes else { throw ShareHandoffError.sizeLimit }
    let directory = try openRoot()
    defer { Darwin.close(directory) }
    let id = UUID()
    let partial = "." + id.uuidString.lowercased() + ".partial"
    let ready = leaf(id, phase: "ready")
    var output = Darwin.openat(
      directory, partial, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard output >= 0 else { throw ShareHandoffError.storage }
    var info = stat()
    guard Darwin.fstat(output, &info) == 0 else {
      Darwin.close(output)
      throw ShareHandoffError.cleanupRequired(id)
    }
    let identity = Identity(info)
    var published = false
    defer { if output >= 0 { Darwin.close(output) } }
    do {
      try Self.protect(root.appendingPathComponent(partial), descriptor: output, mode: 0o600)
      let record = Record(version: 1, id: id, filename: filename, length: original.size)
      let metadata = try JSONEncoder().encode(record)
      guard metadata.count <= 2_048 else { throw ShareHandoffError.invalidName }
      let count = UInt32(metadata.count)
      try Self.write(
        Self.magic
          + Data([
            UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
            UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count),
          ]) + metadata, to: output, check: checkCancellation)
      try Self.stream(input, length: original.size, check: checkCancellation) { bytes in
        try Self.write(bytes, to: output, check: checkCancellation)
      }
      guard try Self.fingerprint(input, path: source.path) == original else {
        throw ShareHandoffError.changedFile
      }
      guard Darwin.fsync(output) == 0 else { throw ShareHandoffError.storage }
      let closed = Darwin.close(output)
      output = -1
      guard closed == 0 else { throw ShareHandoffError.storage }
      try checkCancellation()
      try verifyRoot(directory)
      guard Darwin.renameatx_np(directory, partial, directory, ready, UInt32(RENAME_EXCL)) == 0
      else {
        throw ShareHandoffError.storage
      }
      published = true
      // A consumer can claim immediately after rename. Never roll back a committed publication.
      guard Darwin.fsync(directory) == 0 else { throw ShareHandoffError.publicationUncertain(id) }
      return id
    } catch {
      if !published {
        do { try Self.remove(partial, in: directory, identity: identity) } catch {
          throw ShareHandoffError.cleanupRequired(id)
        }
      }
      throw error
    }
  }

  /// Atomically claims exactly one known opaque ID, then supplies bounded payload chunks once.
  /// receive owns its own transactional destination. On failure/cancellation the claimed envelope
  /// remains quarantined; this API never resumes it or republishes it as ready.
  public func consume(
    _ id: UUID, checkCancellation: () throws -> Void = { try Task.checkCancellation() },
    receive: (ShareHandoffMetadata, Data) throws -> Void
  ) throws -> ShareHandoffMetadata {
    let claim = try self.claim(id, checkCancellation: checkCancellation, receive: receive)
    try finish(claim)
    return claim.metadata
  }

  struct Claim: Sendable {
    let metadata: ShareHandoffMetadata
    fileprivate let fingerprint: Fingerprint
  }

  /// Keep the claimed envelope until the caller's protected upload stage commits.
  func claim(
    _ id: UUID, checkCancellation: () throws -> Void = { try Task.checkCancellation() },
    receive: (ShareHandoffMetadata, Data) throws -> Void
  ) throws -> Claim {
    try checkCancellation()
    let directory = try openRoot()
    defer { Darwin.close(directory) }
    let ready = leaf(id, phase: "ready")
    let claimed = leaf(id, phase: "claimed")
    let input = Darwin.openat(directory, ready, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard input >= 0 else { throw ShareHandoffError.unavailable }
    defer { Darwin.close(input) }
    let before = try Self.fingerprint(input, parent: directory, name: ready)
    try Self.requirePrivate(input, path: root.appendingPathComponent(ready).path)
    let metadata = try Self.readRecord(id, from: input, size: before.size)
    try checkCancellation()
    guard try Self.fingerprint(input, parent: directory, name: ready) == before else {
      throw ShareHandoffError.changedFile
    }
    try verifyRoot(directory)
    guard Darwin.renameatx_np(directory, ready, directory, claimed, UInt32(RENAME_EXCL)) == 0 else {
      throw ShareHandoffError.claimedOrUncertain(id)
    }
    guard Darwin.fsync(directory) == 0 else { throw ShareHandoffError.claimedOrUncertain(id) }
    let snapshot = try Self.fingerprint(input, parent: directory, name: claimed)
    guard snapshot.identity == before.identity, snapshot.size == before.size,
      snapshot.modified == before.modified, snapshot.modifiedNanos == before.modifiedNanos
    else { throw ShareHandoffError.changedFile }
    if metadata.length == 0 {
      try checkCancellation()
      try receive(metadata, Data())
    }
    try Self.stream(input, length: metadata.length, check: checkCancellation) {
      try receive(metadata, $0)
    }
    try checkCancellation()
    guard try Self.fingerprint(input, parent: directory, name: claimed) == snapshot else {
      throw ShareHandoffError.changedFile
    }
    try verifyRoot(directory)
    return Claim(metadata: metadata, fingerprint: snapshot)
  }

  func finish(_ claim: Claim) throws {
    let directory = try openRoot()
    defer { Darwin.close(directory) }
    let id = claim.metadata.id
    let name = leaf(id, phase: "claimed")
    let fd = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw ShareHandoffError.cleanupRequired(id) }
    defer { Darwin.close(fd) }
    guard try Self.fingerprint(fd, parent: directory, name: name) == claim.fingerprint
    else { throw ShareHandoffError.cleanupRequired(id) }
    try verifyRoot(directory)
    try Self.remove(name, in: directory, identity: claim.fingerprint.identity)
    guard Darwin.fsync(directory) == 0 else { throw ShareHandoffError.cleanupRequired(id) }
  }

  private struct Record: Codable {
    let version: Int
    let id: UUID
    let filename: String
    let length: Int64
  }

  private static func readRecord(_ id: UUID, from input: Int32, size: Int64) throws
    -> ShareHandoffMetadata
  {
    guard size <= maximumPayloadBytes + 2_060 else { throw ShareHandoffError.sizeLimit }
    let header = try read(input, count: 12)
    guard header.prefix(8) == magic else { throw ShareHandoffError.invalidSource }
    let count = header.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    guard count > 0, count <= 2_048 else { throw ShareHandoffError.invalidSource }
    let record: Record
    do {
      record = try JSONDecoder().decode(Record.self, from: read(input, count: Int(count)))
    } catch { throw ShareHandoffError.invalidSource }
    try name(record.filename)
    guard record.version == 1, record.id == id, record.length >= 0,
      record.length <= maximumPayloadBytes, size == 12 + Int64(count) + record.length
    else { throw ShareHandoffError.invalidSource }
    return ShareHandoffMetadata(id: id, filename: record.filename, length: record.length)
  }
  fileprivate struct Identity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
    }
  }
  fileprivate struct Fingerprint: Equatable, Sendable {
    let identity: Identity
    let size: Int64
    let modified: Int
    let modifiedNanos: Int
    let changed: Int
    let changedNanos: Int
    init(_ info: stat) {
      identity = Identity(info)
      size = info.st_size
      modified = info.st_mtimespec.tv_sec
      modifiedNanos = info.st_mtimespec.tv_nsec
      changed = info.st_ctimespec.tv_sec
      changedNanos = info.st_ctimespec.tv_nsec
    }
  }

  private func leaf(_ id: UUID, phase: String) -> String {
    id.uuidString.lowercased() + "." + phase
  }
  private func openRoot() throws -> Int32 {
    let descriptor = try Self.directory(root)
    do {
      try verifyRoot(descriptor)
      return descriptor
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }
  private func verifyRoot(_ descriptor: Int32) throws {
    var info = stat()
    var named = stat()
    guard Darwin.fstat(descriptor, &info) == 0, Darwin.lstat(root.path, &named) == 0,
      Identity(info) == rootIdentity, Identity(named) == rootIdentity,
      info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700
    else { throw ShareHandoffError.invalidRoot }
  }
  private static func directory(_ url: URL) throws -> Int32 {
    var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard current >= 0 else { throw ShareHandoffError.invalidRoot }
    for part in url.pathComponents.dropFirst() {
      let next = Darwin.openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      Darwin.close(current)
      guard next >= 0 else { throw ShareHandoffError.invalidRoot }
      current = next
    }
    return current
  }
  private static func local(_ url: URL) throws {
    guard url.isFileURL, url.query == nil, url.fragment == nil, url.user == nil,
      url.password == nil,
      url.host == nil || url.host == "" || url.host == "localhost",
      !url.path.utf8.contains(0), !url.pathComponents.contains("..")
    else { throw ShareHandoffError.invalidSource }
  }
  private static func name(_ value: String) throws {
    guard value.utf16.count <= 255, value.utf8.count <= 1_024 else {
      throw ShareHandoffError.invalidName
    }
    do { try EndpointPolicy.validateName(value) } catch { throw ShareHandoffError.invalidName }
  }
  private static func protect(_ url: URL, descriptor: Int32, mode: mode_t) throws {
    guard Darwin.fchmod(descriptor, mode) == 0 else { throw ShareHandoffError.storage }
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      } catch { throw ShareHandoffError.storage }
    #endif
  }
  private static func requirePrivate(_ descriptor: Int32, path: String) throws {
    var info = stat()
    guard Darwin.fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
      info.st_mode & 0o777 == 0o600
    else { throw ShareHandoffError.storage }
    #if os(iOS)
      let attributes: [FileAttributeKey: Any]
      do { attributes = try FileManager.default.attributesOfItem(atPath: path) } catch {
        throw ShareHandoffError.storage
      }
      guard attributes[.protectionKey] as? String == FileProtectionType.complete.rawValue else {
        throw ShareHandoffError.storage
      }
    #endif
  }
  private static func fingerprint(_ fd: Int32, path: String) throws -> Fingerprint {
    var named = stat()
    guard Darwin.lstat(path, &named) == 0 else { throw ShareHandoffError.changedFile }
    return try fingerprint(fd, named: named)
  }
  private static func fingerprint(_ fd: Int32, parent: Int32, name: String) throws -> Fingerprint {
    var named = stat()
    guard Darwin.fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
      throw ShareHandoffError.changedFile
    }
    return try fingerprint(fd, named: named)
  }
  private static func fingerprint(_ fd: Int32, named: stat) throws -> Fingerprint {
    var info = stat()
    guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      named.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, named.st_nlink == 1,
      info.st_size >= 0, Fingerprint(info) == Fingerprint(named)
    else { throw ShareHandoffError.changedFile }
    return Fingerprint(info)
  }
  private static func remove(_ name: String, in directory: Int32, identity: Identity) throws {
    var info = stat()
    guard Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, Identity(info) == identity,
      Darwin.unlinkat(directory, name, 0) == 0
    else { throw ShareHandoffError.storage }
  }
  private static func read(_ fd: Int32, count: Int) throws -> Data {
    var data = Data(count: count)
    var offset = 0
    while offset < count {
      let got = data.withUnsafeMutableBytes {
        Darwin.read(fd, $0.baseAddress!.advanced(by: offset), count - offset)
      }
      if got < 0, errno == EINTR { continue }
      guard got > 0 else { throw ShareHandoffError.changedFile }
      offset += got
    }
    return data
  }
  private static func stream(
    _ fd: Int32, length: Int64, check: () throws -> Void, receive: (Data) throws -> Void
  ) throws {
    var remaining = length
    while remaining > 0 {
      try check()
      let chunk = try read(fd, count: Int(min(remaining, 64 * 1_024)))
      try receive(chunk)
      remaining -= Int64(chunk.count)
    }
  }
  private static func write(_ data: Data, to fd: Int32, check: () throws -> Void) throws {
    var offset = 0
    while offset < data.count {
      try check()
      let put = data.withUnsafeBytes {
        Darwin.write(fd, $0.baseAddress!.advanced(by: offset), data.count - offset)
      }
      if put < 0, errno == EINTR { continue }
      guard put > 0 else { throw ShareHandoffError.storage }
      offset += put
    }
  }
}
