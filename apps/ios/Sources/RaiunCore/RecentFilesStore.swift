import Foundation

/// Local presentation history, never an actionable file or fresh server result.
/// Resolve through RecentFileLocator hydration before online navigation or actions.
public struct RecentFileLocator: Hashable, Sendable {
  public let accountID: String
  public let server: URL
  public let spaceID: String
  public let resourceID: String
  public let url: URL
  public let name: String
  public let openedAt: Date

  private var identity: [Data] {
    [accountID, server.absoluteString, spaceID, resourceID, url.absoluteString, name]
      .map { Data($0.utf8) }
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.identity == rhs.identity && lhs.openedAt == rhs.openedAt
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(identity)
    hasher.combine(openedAt)
  }
}

public enum RecentFilesStoreError: Error, Equatable, Sendable, LocalizedError {
  case invalidPath, invalidRecord, invalidStore, sizeLimit, accountRemoved, storage

  public var errorDescription: String? {
    switch self {
    case .accountRemoved: "This account was removed. Its recent files cannot be changed."
    case .sizeLimit: "Recent file information exceeds the supported size."
    default: "Recent files could not be opened or updated. Try again."
    }
  }
}

/// A private, at most 100-entry MRU below Library/Recents/UUID. The caller
/// serializes every operation, including queued work. Record only after local
/// presentation has completed; call order determines recency even if the clock
/// changes. This records presentation provenance, not successful document rendering.
/// JSON is bounded to 4 MiB, IDs/names to 4 KiB and URL strings to 16 KiB.
/// OfflineRecord has no DAV root: URL validation is structural, and fresh Space
/// discovery plus ordinary listings are required before using restored locators.
public struct RecentFilesStore: Sendable {
  private struct Entry: Codable {
    let spaceID: String
    let resourceID: String
    let url: URL
    let name: String
    let openedAt: Date
  }

  private struct Archive: Codable {
    let version: Int
    let accountID: String
    let server: URL
    let entries: [Entry]
  }

  private let disk: RecentFilesDisk
  private static let maximumEntries = 100

  /// Root must be an existing private app Library directory.
  public init(root: URL) throws { disk = try RecentFilesDisk(root: root) }

  public func read(account: CloudAccount) throws -> [RecentFileLocator] {
    try Task.checkCancellation()
    _ = try EndpointPolicy(server: account.server)
    return try disk.withAccount(account.id) { descriptor, _ in
      if try disk.isRemoved(in: descriptor) {
        try disk.discardPayloads(in: descriptor)
        return []
      }
      return try load(account: account, descriptor: descriptor).map {
        locator($0, account: account)
      }
    }
  }

  /// Accepts an ordinary offline file's metadata, never a local file path or token.
  /// The caller must already have verified and presented its private offline file.
  /// Precommit failures preserve prior history. A directory sync failure after
  /// rename can report an error with the replacement already present.
  public func record(account: CloudAccount, record: OfflineRecord, presentedAt: Date) throws {
    try Task.checkCancellation()
    let entry = try Self.validatedEntry(account: account, record: record, presentedAt: presentedAt)
    try disk.withAccount(account.id) { descriptor, url in
      guard try !disk.isRemoved(in: descriptor) else { throw RecentFilesStoreError.accountRemoved }
      var entries = try load(account: account, descriptor: descriptor)
      entries.removeAll { sameResource($0, entry) }
      entries.insert(entry, at: 0)
      try save(
        Array(entries.prefix(Self.maximumEntries)), account: account, in: descriptor, url: url)
    }
  }

  /// Pure metadata admission before presenting a local file. This performs no
  /// disk IO and proves neither ownership of local bytes nor presentation success.
  public static func validatePresentationMetadata(
    account: CloudAccount, record: OfflineRecord
  ) throws {
    _ = try validatedEntry(
      account: account, record: record, presentedAt: Date(timeIntervalSince1970: 0))
  }

  private static func validatedEntry(
    account: CloudAccount, record: OfflineRecord, presentedAt: Date
  ) throws -> Entry {
    guard UUID(uuidString: account.id) != nil,
      record.accountID.utf8.elementsEqual(account.id.utf8),
      UUID(uuidString: record.id) != nil, !record.item.isFolder,
      !record.item.isEncryptedBoundary, let size = record.item.size, size >= 0,
      record.savedAt.timeIntervalSince1970.isFinite
    else { throw RecentFilesStoreError.invalidRecord }
    let entry = Entry(
      spaceID: record.spaceID, resourceID: record.item.id, url: record.item.url,
      name: record.item.name, openedAt: presentedAt)
    try Self.validate(
      Self.archive([entry], account: account), account: account, failure: .invalidRecord)
    return entry
  }

  /// Forgetting history never removes an offline file or changes the server.
  public func forget(_ locator: RecentFileLocator, account: CloudAccount) throws {
    try Task.checkCancellation()
    guard locator.accountID.utf8.elementsEqual(account.id.utf8),
      locator.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw RecentFilesStoreError.invalidRecord }
    let entry = Entry(
      spaceID: locator.spaceID, resourceID: locator.resourceID, url: locator.url,
      name: locator.name, openedAt: locator.openedAt)
    try Self.validate(
      Self.archive([entry], account: account), account: account, failure: .invalidRecord)
    try disk.withAccount(account.id) { descriptor, url in
      guard try !disk.isRemoved(in: descriptor) else { throw RecentFilesStoreError.accountRemoved }
      let entries = try load(account: account, descriptor: descriptor)
      try save(
        entries.filter { !sameResource($0, entry) }, account: account, in: descriptor, url: url)
    }
  }

  /// Call ONLY after durable account-removal journal intent and cancellation plus
  /// draining of all queued account work. A synced permanent marker precedes
  /// payload deletion, survives partial cleanup and rejects late writes forever.
  /// Does not decode history. A new sign-in must have a fresh account UUID.
  public func removeAccount(accountID: String) throws {
    try disk.removeAccount(accountID: accountID)
  }

  private static func archive(_ entries: [Entry], account: CloudAccount) -> Archive {
    Archive(version: 1, accountID: account.id, server: account.server, entries: entries)
  }

  private func locator(_ entry: Entry, account: CloudAccount) -> RecentFileLocator {
    RecentFileLocator(
      accountID: account.id, server: account.server, spaceID: entry.spaceID,
      resourceID: entry.resourceID, url: entry.url, name: entry.name, openedAt: entry.openedAt)
  }

  private func sameResource(_ lhs: Entry, _ rhs: Entry) -> Bool {
    lhs.spaceID.utf8.elementsEqual(rhs.spaceID.utf8)
      && lhs.resourceID.utf8.elementsEqual(rhs.resourceID.utf8)
  }

  private func load(account: CloudAccount, descriptor: Int32) throws -> [Entry] {
    try disk.discardPending(in: descriptor)
    guard let data = try disk.readLeaf("recents.json", in: descriptor) else { return [] }
    let decoded: Archive
    do { decoded = try JSONDecoder().decode(Archive.self, from: data) } catch {
      throw RecentFilesStoreError.invalidStore
    }
    try Self.validate(decoded, account: account, failure: .invalidStore)
    return decoded.entries
  }

  private func save(_ entries: [Entry], account: CloudAccount, in descriptor: Int32, url: URL)
    throws
  {
    let value = Self.archive(entries, account: account)
    try Self.validate(value, account: account, failure: .invalidRecord)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let data = try encoder.encode(value)
    guard data.count <= RecentFilesDisk.maximumBytes else { throw RecentFilesStoreError.sizeLimit }
    try Task.checkCancellation()
    try disk.replace(data, in: descriptor, accountURL: url)
  }

  private static func validate(
    _ archive: Archive, account: CloudAccount, failure: RecentFilesStoreError
  ) throws {
    guard archive.version == 1, archive.entries.count <= Self.maximumEntries,
      archive.accountID.utf8.elementsEqual(account.id.utf8),
      archive.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw failure }
    let policy = try EndpointPolicy(server: account.server)
    let prefix = account.server.appendingPathComponent("dav/spaces").cloudPathSegments.map {
      Data($0.utf8)
    }
    var budget = 0
    func bounded(_ text: String, maximum: Int = 4_096) throws {
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        text.utf8.count <= maximum,
        !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw failure }
      budget += text.utf8.count
      guard budget <= RecentFilesDisk.maximumBytes else { throw RecentFilesStoreError.sizeLimit }
    }
    try bounded(archive.accountID)
    try bounded(archive.server.absoluteString, maximum: 16_384)
    var identities = Set<[Data]>()
    for entry in archive.entries {
      try Task.checkCancellation()
      try bounded(entry.spaceID)
      try bounded(entry.resourceID)
      try bounded(entry.name)
      try bounded(entry.url.absoluteString, maximum: 16_384)
      try policy.sameOrigin(entry.url)
      try policy.refuseVault(entry.url)
      try EndpointPolicy.validateName(entry.name)
      let path = entry.url.cloudPathSegments.map { Data($0.utf8) }
      guard path.count >= prefix.count + 2, Array(path.prefix(prefix.count)) == prefix,
        !entry.url.hasDirectoryPath, entry.openedAt.timeIntervalSince1970.isFinite,
        entry.openedAt.timeIntervalSince1970 >= 0,
        identities.insert([Data(entry.spaceID.utf8), Data(entry.resourceID.utf8)]).inserted
      else { throw failure }
    }
  }
}
