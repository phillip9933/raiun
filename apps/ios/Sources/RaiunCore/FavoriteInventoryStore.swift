import Darwin
import Foundation

/// Restored metadata is cached, never a newly verified server snapshot. Kind is
/// unknown; resolve locators through ordinary listings before item actions.
public struct CachedFavoriteInventory: Sendable {
  public let accountID: String
  public let server: URL
  public let fetchedAt: Date
  public let spaces: [CloudSpace]
  public let locators: [FavoriteLocator]
}

public enum FavoriteInventoryStoreError: Error, Equatable, Sendable, LocalizedError {
  case invalidPath, invalidCache, invalidSnapshot, sizeLimit, accountRemoved, storage

  public var errorDescription: String? {
    switch self {
    case .accountRemoved: "This account was removed. Its saved Favorites cannot be changed."
    case .sizeLimit: "Favorites is too large to save on this device."
    default: "Saved Favorites could not be opened or updated. Refresh to try again."
    }
  }
}

/// The root is an existing private app directory; data lives below Favorites/UUID.
/// Serialize every read, write and removal, including queued disk work. Account
/// removal is permanent for that UUID. A new sign-in must use a fresh UUID.
/// Private root ownership is required; checks do not defeat a concurrent hostile
/// writer in the same process. No method constructs a fresh FavoriteSnapshot.
public struct FavoriteInventoryStore: Sendable {
  private struct Entry: Codable {
    let spaceID: String
    let resourceID: String
    let url: URL
  }
  private struct Archive: Codable {
    let version: Int
    let accountID: String
    let server: URL
    let fetchedAt: Date
    let spaces: [CloudSpace]
    let locators: [Entry]
  }

  static let maximumBytes = 64 * 1_024 * 1_024
  private static let maximumItems = 100_000
  private static let inventory = "inventory.json"
  private static let pending = "inventory.json.pending"
  private static let removed = "removed"
  private let root: URL

  public init(root: URL) throws {
    guard root.isFileURL, root.host == nil || root.host == "" || root.host == "localhost",
      root.query == nil, root.fragment == nil, root.path != "/", !root.lastPathComponent.isEmpty
    else { throw FavoriteInventoryStoreError.invalidPath }
    let canonical = root.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(root.lastPathComponent, isDirectory: true).standardizedFileURL
    guard canonical.path != "/", !canonical.lastPathComponent.isEmpty else {
      throw FavoriteInventoryStoreError.invalidPath
    }
    self.root = canonical
  }

  public func read(account: CloudAccount) throws -> CachedFavoriteInventory? {
    try Task.checkCancellation()
    _ = try EndpointPolicy(server: account.server)
    return try withAccount(account.id) { descriptor, _ in
      if try isRemoved(in: descriptor) {
        try discardPayloads(in: descriptor)
        return nil
      }
      try discardPending(in: descriptor)
      guard let bytes = try readLeaf(Self.inventory, in: descriptor) else { return nil }
      let archive: Archive
      do { archive = try JSONDecoder().decode(Archive.self, from: bytes) } catch {
        throw FavoriteInventoryStoreError.invalidCache
      }
      guard archive.version == 1 else { throw FavoriteInventoryStoreError.invalidCache }
      let spaces = try validate(archive, account: account, failure: .invalidCache)
      let locators = try archive.locators.map { entry in
        guard let space = spaces[Data(entry.spaceID.utf8)] else {
          throw FavoriteInventoryStoreError.invalidCache
        }
        return FavoriteLocator(
          accountID: account.id, space: space, resourceID: entry.resourceID, url: entry.url)
      }
      return CachedFavoriteInventory(
        accountID: account.id, server: account.server, fetchedAt: archive.fetchedAt,
        spaces: archive.spaces, locators: locators)
    }
  }

  /// Only the verified server snapshot type can enter the cache write boundary.
  /// Validation and precommit failures preserve the prior cache. A sync failure
  /// after atomic rename can report an error with the replacement already present.
  public func write(
    _ snapshot: FavoriteSnapshot, for account: CloudAccount, fetchedAt: Date = Date()
  ) throws {
    try Task.checkCancellation()
    try withAccount(account.id) { descriptor, url in
      guard try !isRemoved(in: descriptor) else { throw FavoriteInventoryStoreError.accountRemoved }
      guard snapshot.accountID.utf8.elementsEqual(account.id.utf8),
        snapshot.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
        snapshot.locators.count <= Self.maximumItems, snapshot.spaces.count <= Self.maximumItems
      else { throw FavoriteInventoryStoreError.invalidSnapshot }
      let archive = Archive(
        version: 1, accountID: snapshot.accountID, server: snapshot.server, fetchedAt: fetchedAt,
        spaces: snapshot.spaces,
        locators: snapshot.locators.map {
          Entry(spaceID: $0.space.id, resourceID: $0.resourceID, url: $0.url)
        })
      let spaces = try validate(archive, account: account, failure: .invalidSnapshot)
      for locator in snapshot.locators {
        try Task.checkCancellation()
        guard locator.accountID.utf8.elementsEqual(account.id.utf8),
          let space = spaces[Data(locator.space.id.utf8)],
          locator.space.rootItemID.utf8.elementsEqual(space.rootItemID.utf8),
          locator.space.davRoot.absoluteString.utf8.elementsEqual(
            space.davRoot.absoluteString.utf8),
          locator.space.name.utf8.elementsEqual(space.name.utf8)
        else { throw FavoriteInventoryStoreError.invalidSnapshot }
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.withoutEscapingSlashes]
      let data: Data
      do { data = try encoder.encode(archive) } catch {
        throw FavoriteInventoryStoreError.invalidSnapshot
      }
      guard data.count <= Self.maximumBytes else { throw FavoriteInventoryStoreError.sizeLimit }
      try Task.checkCancellation()
      try replace(data, in: descriptor, accountURL: url)
    }
  }

  /// Publishes and syncs a small tombstone before unlinking fixed payload names.
  /// Does not decode inventory JSON. Idempotent after interruption; late writes
  /// reject the tombstone even from another store instance after restart.
  public func removeAccount(accountID: String) throws {
    try withAccount(accountID) { descriptor, url in
      let exists = try isRemoved(in: descriptor)
      let flags = O_WRONLY | O_NOFOLLOW | O_NONBLOCK | (exists ? 0 : O_CREAT | O_EXCL)
      let marker = Darwin.openat(descriptor, Self.removed, flags, mode_t(0o600))
      guard marker >= 0 else { throw FavoriteInventoryStoreError.storage }
      defer { Darwin.close(marker) }
      try Self.protect(url.appendingPathComponent(Self.removed), descriptor: marker, mode: 0o600)
      guard Darwin.fsync(marker) == 0 else { throw FavoriteInventoryStoreError.storage }
      guard Darwin.fsync(descriptor) == 0 else { throw FavoriteInventoryStoreError.storage }
      try discardPayloads(in: descriptor)
    }
  }

  private func validate(
    _ archive: Archive, account: CloudAccount, failure: FavoriteInventoryStoreError
  ) throws -> [Data: CloudSpace] {
    let policy = try EndpointPolicy(server: account.server)
    guard archive.accountID.utf8.elementsEqual(account.id.utf8),
      archive.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      archive.fetchedAt.timeIntervalSince1970.isFinite,
      archive.fetchedAt.timeIntervalSince1970 >= 0,
      archive.spaces.count <= Self.maximumItems, archive.locators.count <= Self.maximumItems
    else { throw failure }
    var budget = 0
    func bounded(_ text: String, maximum: Int = 4_096) throws {
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        text.utf8.count <= maximum,
        !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw failure }
      budget += text.utf8.count
      guard budget <= Self.maximumBytes else { throw FavoriteInventoryStoreError.sizeLimit }
    }
    try bounded(archive.accountID)
    try bounded(archive.server.absoluteString, maximum: 16_384)
    var spaces: [Data: CloudSpace] = [:]
    var roots = Set<[Data]>()
    for space in archive.spaces {
      try Task.checkCancellation()
      try bounded(space.id)
      try bounded(space.name)
      try bounded(space.rootItemID)
      try bounded(space.davRoot.absoluteString, maximum: 16_384)
      try policy.davRoot(space.davRoot)
      guard spaces.updateValue(space, forKey: Data(space.id.utf8)) == nil,
        roots.insert(Self.pathKey(space.davRoot)).inserted
      else { throw failure }
    }
    var identities = Set<[Data]>()
    var paths = Set<[Data]>()
    for entry in archive.locators {
      try Task.checkCancellation()
      try bounded(entry.spaceID)
      try bounded(entry.resourceID)
      try bounded(entry.url.absoluteString, maximum: 16_384)
      guard let owner = spaces[Data(entry.spaceID.utf8)] else { throw failure }
      try policy.resource(entry.url, in: owner.davRoot, allowRoot: false)
      let root = Self.pathKey(owner.davRoot)
      let path = Self.pathKey(entry.url)
      guard Array(path.prefix(root.count)) == root,
        identities.insert([Data(entry.spaceID.utf8), Data(entry.resourceID.utf8)]).inserted,
        paths.insert(path).inserted
      else { throw failure }
    }
    return spaces
  }

  private static func pathKey(_ url: URL) -> [Data] { url.cloudPathSegments.map { Data($0.utf8) } }

  private func withAccount<Value>(_ id: String, _ operation: (Int32, URL) throws -> Value) throws
    -> Value
  {
    guard let uuid = UUID(uuidString: id) else { throw FavoriteInventoryStoreError.invalidPath }
    let parent = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard parent >= 0 else { throw FavoriteInventoryStoreError.invalidPath }
    defer { Darwin.close(parent) }
    let favoritesURL = root.appendingPathComponent("Favorites", isDirectory: true)
    let favorites = try directory("Favorites", in: parent, url: favoritesURL)
    defer { Darwin.close(favorites) }
    guard Darwin.fsync(parent) == 0 else { throw FavoriteInventoryStoreError.storage }
    let accountURL = favoritesURL.appendingPathComponent(
      uuid.uuidString.lowercased(), isDirectory: true)
    let account = try directory(uuid.uuidString.lowercased(), in: favorites, url: accountURL)
    defer { Darwin.close(account) }
    guard Darwin.fsync(favorites) == 0 else { throw FavoriteInventoryStoreError.storage }
    return try operation(account, accountURL)
  }

  private func directory(_ name: String, in parent: Int32, url: URL) throws -> Int32 {
    guard Darwin.mkdirat(parent, name, mode_t(0o700)) == 0 || errno == EEXIST else {
      throw FavoriteInventoryStoreError.storage
    }
    let descriptor = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw FavoriteInventoryStoreError.invalidPath }
    do {
      try Self.protect(url, descriptor: descriptor, mode: 0o700)
      var excluded = url
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try excluded.setResourceValues(values)
      return descriptor
    } catch {
      Darwin.close(descriptor)
      if let failure = error as? FavoriteInventoryStoreError { throw failure }
      throw FavoriteInventoryStoreError.storage
    }
  }

  private static func protect(_ url: URL, descriptor: Int32, mode: mode_t) throws {
    guard Darwin.fchmod(descriptor, mode) == 0 else { throw FavoriteInventoryStoreError.storage }
    #if os(iOS)
      do {
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      } catch { throw FavoriteInventoryStoreError.storage }
    #endif
  }

  private func information(_ name: String, in directory: Int32) throws -> stat? {
    var value = stat()
    guard Darwin.fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw FavoriteInventoryStoreError.storage
    }
    guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
      value.st_mode & 0o777 == 0o600, value.st_size >= 0
    else { throw FavoriteInventoryStoreError.invalidPath }
    return value
  }

  private func isRemoved(in directory: Int32) throws -> Bool {
    guard let marker = try information(Self.removed, in: directory) else { return false }
    guard marker.st_size == 0 else { throw FavoriteInventoryStoreError.invalidCache }
    return true
  }

  private func readLeaf(_ name: String, in directory: Int32) throws -> Data? {
    guard let original = try information(name, in: directory) else { return nil }
    guard original.st_size <= Self.maximumBytes else { throw FavoriteInventoryStoreError.sizeLimit }
    let file = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard file >= 0 else { throw FavoriteInventoryStoreError.invalidPath }
    defer { Darwin.close(file) }
    var opened = stat()
    guard Darwin.fstat(file, &opened) == 0, Self.sameFile(original, opened) else {
      throw FavoriteInventoryStoreError.invalidPath
    }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
      try Task.checkCancellation()
      let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress!, $0.count) }
      if count < 0 {
        if errno == EINTR { continue }
        throw FavoriteInventoryStoreError.storage
      }
      if count == 0 { break }
      guard result.count <= Self.maximumBytes - count else {
        throw FavoriteInventoryStoreError.sizeLimit
      }
      result.append(contentsOf: buffer.prefix(count))
    }
    guard let named = try information(name, in: directory),
      Darwin.fstat(file, &opened) == 0, Self.sameFile(original, opened),
      Self.sameFile(original, named),
      Int64(result.count) == original.st_size
    else { throw FavoriteInventoryStoreError.invalidPath }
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

  private func replace(_ data: Data, in directory: Int32, accountURL: URL) throws {
    _ = try information(Self.inventory, in: directory)
    try discardPending(in: directory)
    let file = Darwin.openat(
      directory, Self.pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard file >= 0 else { throw FavoriteInventoryStoreError.storage }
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
          throw FavoriteInventoryStoreError.storage
        }
        guard count > 0 else { throw FavoriteInventoryStoreError.storage }
        offset += count
      }
    }
    guard Darwin.fsync(file) == 0 else { throw FavoriteInventoryStoreError.storage }
    try Task.checkCancellation()
    guard try !isRemoved(in: directory) else { throw FavoriteInventoryStoreError.accountRemoved }
    guard Darwin.renameat(directory, Self.pending, directory, Self.inventory) == 0 else {
      throw FavoriteInventoryStoreError.storage
    }
    published = true
    guard Darwin.fsync(directory) == 0 else { throw FavoriteInventoryStoreError.storage }
  }

  private func discardPending(in directory: Int32) throws {
    if try information(Self.pending, in: directory) != nil {
      guard Darwin.unlinkat(directory, Self.pending, 0) == 0,
        Darwin.fsync(directory) == 0
      else { throw FavoriteInventoryStoreError.storage }
    }
  }

  private func discardPayloads(in directory: Int32) throws {
    for name in [Self.inventory, Self.pending] {
      if try information(name, in: directory) != nil {
        guard Darwin.unlinkat(directory, name, 0) == 0 else {
          throw FavoriteInventoryStoreError.storage
        }
      }
    }
    guard Darwin.fsync(directory) == 0 else { throw FavoriteInventoryStoreError.storage }
  }
}
