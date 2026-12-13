import Foundation

/// Sync pairs are never offered to the one-way backup runner.
public struct FolderSyncPair: Codable, Identifiable, Sendable {
  public let id: UUID
  public let name: String
  public let source: FolderBackupSource
  public let space: CloudSpace
  public let folder: URL
  public let folderID: String
  public let lineage: [Data]
  public private(set) var lastVerifiedCopy: Date?
  private var receipts: [Receipt] = []

  public init(
    name: String, source: FolderBackupSource, space: CloudSpace, folder: URL,
    folderID: String, lineage: [Data]
  ) {
    id = UUID()
    self.name = name
    self.source = source
    self.space = space
    self.folder = folder
    self.folderID = folderID
    self.lineage = lineage
  }

  private struct Receipt: Codable, Sendable {
    let name: String
    let digest: String?
    let resourceID: String?
    let etag: String?

    func history() throws -> FolderSyncReview.Entry<FolderSyncReview.History> {
      try EndpointPolicy.validateName(name)
      guard name.utf8.count <= 255 else { throw FolderBackupProfileError.invalidProfile }
      if digest == nil && resourceID == nil && etag == nil {
        return .init(name: name, value: .init(baseline: nil, pendingDownload: true))
      }
      guard let digest, let resourceID,
        let local = FolderSyncDecision.Local(sha256: digest),
        let remote = FolderSyncDecision.Remote(resourceID: resourceID, etag: etag)
      else { throw FolderBackupProfileError.invalidProfile }
      return .init(
        name: name,
        value: .init(baseline: .init(local: local, remote: remote), pendingDownload: false))
    }
  }

  public func compare(
    local: FolderSyncReview.Inventory<FolderSyncDecision.Local>,
    remote: FolderSyncReview.Inventory<FolderSyncDecision.Remote>
  ) throws -> [FolderSyncPreview.Row] {
    try FolderSyncReview.compare(
      local: local, remote: remote, history: receipts.map { try $0.history() })
  }

  mutating func record(name: String, verified: FolderSyncDecision.Baseline?) throws {
    let receipt = Receipt(
      name: name, digest: verified?.local.sha256, resourceID: verified?.remote.resourceID,
      etag: verified?.remote.etag)
    _ = try receipt.history()
    if let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
      if receipts[index].digest != nil {
        // An explicit restore may reconfirm the same evidence, never replace it.
        guard let verified, try receipts[index].history().value.baseline == verified else {
          throw FolderSyncPreview.Failure.stale
        }
      }
      receipts[index] = receipt
    } else {
      guard receipts.count < 10_000 else { throw FolderSyncReview.Failure.tooLarge }
      receipts.append(receipt)
    }
    if verified != nil { lastVerifiedCopy = Date() }
  }

  func validate(account: CloudAccount) throws {
    guard space.isPersonal == true || space.isProject == true,
      (1...256).contains(lineage.count), lineage.allSatisfy({ $0.count == 32 }),
      receipts.count <= 10_000, Set(receipts.map { Data($0.name.utf8) }).count == receipts.count
    else { throw FolderBackupProfileError.invalidProfile }
    try FolderBackupProfile(
      name: name, source: source, space: space, destination: folder, destinationItemID: folderID,
      exclusions: "", dateOrganization: "NONE", timeZoneIdentifier: "UTC"
    ).validate(for: account)
    for receipt in receipts { _ = try receipt.history() }
  }

  public static func overlaps(_ lhs: [Data], _ rhs: [Data]) -> Bool {
    guard let left = lhs.last, let right = rhs.last else { return true }
    return lhs.contains(right) || rhs.contains(left)
  }

  public func overlaps(space other: CloudSpace, folder url: URL) -> Bool {
    guard space.id.utf8.elementsEqual(other.id.utf8) else { return false }
    let a = folder.cloudPathSegments.map(FolderSyncReview.foldedName)
    let b = url.cloudPathSegments.map(FolderSyncReview.foldedName)
    return a.starts(with: b) || b.starts(with: a)
  }
}

public struct SavedSyncPairs: Sendable {
  public let pairs: [FolderSyncPair]
  public let revision: UUID?
}

extension FolderBackupProfileStore {
  private struct SyncRecord: Codable {
    let version: Int
    let accountID: String
    let server: URL
    let revision: UUID
    let pairs: [FolderSyncPair]
  }

  private func syncURL(_ id: String, create: Bool) throws -> URL {
    try path(for: id, create: create).deletingPathExtension().appendingPathExtension("sync.json")
  }

  func removeSyncPairs(accountID: String) throws {
    let url = try syncURL(accountID, create: false)
    guard let attrs = try attributes(url) else { return }
    guard attrs[.type] as? FileAttributeType == .typeRegular else {
      throw FolderBackupProfileError.storage
    }
    try FileManager.default.removeItem(at: url)
  }

  private func syncBytes(_ url: URL) throws -> Data? {
    guard let attrs = try attributes(url) else { return nil }
    guard attrs[.type] as? FileAttributeType == .typeRegular,
      let count = (attrs[.size] as? NSNumber)?.intValue, (1...4_194_304).contains(count)
    else { throw FolderBackupProfileError.invalidProfile }
    let bytes = try Data(contentsOf: url)
    guard bytes.count == count else { throw FolderBackupProfileError.changed }
    return bytes
  }

  public func syncPairs(for account: CloudAccount) throws -> SavedSyncPairs {
    try EndpointPolicy.validate(account.server)
    guard let bytes = try syncBytes(syncURL(account.id, create: false)) else {
      return SavedSyncPairs(pairs: [], revision: nil)
    }
    let record = try JSONDecoder().decode(SyncRecord.self, from: bytes)
    guard record.version == 1, record.accountID.utf8.elementsEqual(account.id.utf8),
      record.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      record.pairs.count <= 16, Set(record.pairs.map(\.id)).count == record.pairs.count
    else { throw FolderBackupProfileError.invalidProfile }
    for pair in record.pairs { try pair.validate(account: account) }
    return SavedSyncPairs(pairs: record.pairs, revision: record.revision)
  }

  /// Check only opaque folder fingerprints in other accounts. Never resolve their grants.
  public func hasSyncReservations(account: CloudAccount) throws -> Bool {
    let directory = try syncURL(account.id, create: false).deletingLastPathComponent()
    guard try attributes(directory) != nil else { return false }
    return try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .contains { $0.hasSuffix(".sync.json") }
  }

  public func requireFreeLocalFolder(
    _ lineage: [Data], account: CloudAccount, excluding: UUID? = nil
  ) throws {
    struct Reservations: Decodable {
      struct Pair: Decodable {
        let id: UUID
        let lineage: [Data]
      }
      let pairs: [Pair]
    }
    let own = try syncURL(account.id, create: false)
    let directory = own.deletingLastPathComponent()
    guard try attributes(directory) != nil else { return }
    let urls = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    for url in urls where url.lastPathComponent.hasSuffix(".sync.json") {
      guard let bytes = try syncBytes(url) else { throw FolderBackupProfileError.changed }
      let reservations = try JSONDecoder().decode(Reservations.self, from: bytes)
      for other in reservations.pairs {
        if own.lastPathComponent == url.lastPathComponent && other.id == excluding { continue }
        guard !FolderSyncPair.overlaps(lineage, other.lineage) else {
          throw FolderSyncPreview.Failure.overlap
        }
      }
    }
  }

  public func addSyncPair(_ pair: FolderSyncPair, for account: CloudAccount) throws {
    let saved = try syncPairs(for: account)
    guard saved.pairs.count < 16 else { throw FolderSyncReview.Failure.tooLarge }
    try pair.validate(account: account)
    try requireFreeLocalFolder(pair.lineage, account: account)
    guard
      !saved.pairs.contains(where: {
        $0.id == pair.id || $0.overlaps(space: pair.space, folder: pair.folder)
      })
    else {
      throw FolderSyncPreview.Failure.overlap
    }
    _ = try persistSync(saved.pairs + [pair], account: account)
  }

  public func forgetSyncPair(_ id: UUID, for account: CloudAccount, revision: UUID) throws {
    let saved = try syncPairs(for: account)
    guard saved.revision == revision, saved.pairs.contains(where: { $0.id == id }) else {
      throw FolderSyncPreview.Failure.stale
    }
    _ = try persistSync(saved.pairs.filter { $0.id != id }, account: account)
  }

  public func recordSync(
    _ id: UUID, name: String, verified: FolderSyncDecision.Baseline?,
    for account: CloudAccount, revision: UUID
  ) throws -> UUID {
    let saved = try syncPairs(for: account)
    var pairs = saved.pairs
    guard saved.revision == revision, let index = pairs.firstIndex(where: { $0.id == id }) else {
      throw FolderSyncPreview.Failure.stale
    }
    try pairs[index].record(name: name, verified: verified)
    return try persistSync(pairs, account: account)
  }

  private func persistSync(_ pairs: [FolderSyncPair], account: CloudAccount) throws -> UUID {
    let revision = UUID()
    let record = SyncRecord(
      version: 1, accountID: account.id, server: account.server, revision: revision, pairs: pairs)
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= 4_194_304 else { throw FolderBackupProfileError.storage }
    try bytes.write(
      to: syncURL(account.id, create: true), options: [.atomic, .completeFileProtection])
    return revision
  }
}
