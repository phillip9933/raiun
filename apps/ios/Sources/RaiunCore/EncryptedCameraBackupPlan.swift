import CryptoKit
import Foundation

/// Foreground review planning only. A selection grants no file or server access.
public enum EncryptedCameraBackupPlan {
  public static let observationLimit = 2_048
  public static let reviewLimit = 16
  public static let settleMilliseconds: Int64 = 10_000

  public enum Failure: Error, Equatable, Sendable {
    case invalidSelection, invalidScan, duplicateIdentity, observationLimit, changedSelection
  }

  /// Create a new activation on each explicit enable or destination/source change.
  /// The source ID identifies one protected Files grant, not a filesystem path.
  public struct Selection: Sendable {
    public let activationID: UUID
    public let activatedAt: Date
    public let sourceID: UUID
    let destination: EncryptedDirectory

    public init(
      activationID: UUID, activatedAt: Date, sourceID: UUID,
      account: CloudAccount, destination: EncryptedDirectory
    ) throws {
      try destination.scope.requireAccount(account)
      guard activatedAt.timeIntervalSinceReferenceDate.isFinite,
        destination.lineage.count > 1
      else { throw Failure.invalidSelection }
      self.activationID = activationID
      self.activatedAt = activatedAt
      self.sourceID = sourceID
      self.destination = destination
    }

    func matches(_ other: Self) -> Bool {
      activationID == other.activationID && activatedAt == other.activatedAt
        && sourceID == other.sourceID
        && destination.scope.hasSameIdentity(as: other.destination.scope)
        && destination.url.absoluteString.utf8.elementsEqual(
          other.destination.url.absoluteString.utf8)
        && destination.lineage == other.destination.lineage
    }
  }

  /// A saved preference never recreates a directory handle or a Files grant.
  /// Rebind it to a fresh listing and the current profile before each review.
  public struct Setup: Equatable, Sendable {
    public static let maximumStoredBytes = 1_024

    private struct Record: Codable, Sendable, Equatable {
      let activationID: UUID
      let activatedAt: Date
      let sourceID: UUID
      let profileRevision: UUID
      let destinationDigest: Data
    }

    private let record: Record
    private let binding: Data
    public var sourceID: UUID { record.sourceID }
    public var activatedAt: Date { record.activatedAt }

    public init(
      sourceID: UUID, profileRevision: UUID, activatedAt: Date, account: CloudAccount,
      destination: EncryptedDirectory, proof: Data
    ) throws {
      guard !proof.isEmpty, !account.id.isEmpty else { throw Failure.invalidSelection }
      let selection = try Selection(
        activationID: UUID(), activatedAt: activatedAt, sourceID: sourceID, account: account,
        destination: destination)
      binding = Self.binding(account.id)
      record = Record(
        activationID: selection.activationID, activatedAt: activatedAt, sourceID: sourceID,
        profileRevision: profileRevision,
        destinationDigest: EncryptedOfflineFileIdentity.directoryFingerprint(
          destination, proof: proof))
    }

    public func selection(
      profileRevision: UUID?, account: CloudAccount, destination: EncryptedDirectory,
      proof: Data
    ) throws -> Selection {
      guard profileRevision == record.profileRevision, binding == Self.binding(account.id),
        !proof.isEmpty,
        record.destinationDigest
          == EncryptedOfflineFileIdentity.directoryFingerprint(
            destination, proof: proof)
      else { throw Failure.changedSelection }
      return try Selection(
        activationID: record.activationID, activatedAt: activatedAt, sourceID: sourceID,
        account: account, destination: destination)
    }

    private static func binding(_ accountID: String) -> Data {
      Data("raiun-vault-camera-setup-v1:".utf8) + Data(accountID.utf8)
    }

    public func seal(accountID: String, using key: SymmetricKey) throws -> Data {
      guard key.bitCount == 256, binding == Self.binding(accountID) else {
        throw Failure.invalidSelection
      }
      let box = try AES.GCM.seal(
        JSONEncoder().encode(record), using: key, authenticating: binding)
      guard let bytes = box.combined, bytes.count <= Self.maximumStoredBytes else {
        throw Failure.invalidSelection
      }
      return bytes
    }

    public init(opening bytes: Data, accountID: String, using key: SymmetricKey) throws {
      guard key.bitCount == 256, !accountID.isEmpty, bytes.count <= Self.maximumStoredBytes else {
        throw Failure.invalidSelection
      }
      binding = Self.binding(accountID)
      let contents = try AES.GCM.open(
        AES.GCM.SealedBox(combined: bytes), using: key, authenticating: binding)
      record = try JSONDecoder().decode(Record.self, from: contents)
      guard record.destinationDigest.count == 32,
        activatedAt.timeIntervalSinceReferenceDate.isFinite
      else { throw Failure.invalidSelection }
    }
  }

  public enum Media: Sendable { case photo, video, other }

  /// Metadata from a fresh, coordinated read of the selected source grant.
  /// Provider identity must be stable within that grant. Path is relative to it.
  public struct File: Equatable, Sendable {
    public let id: String
    public let path: [String]
    public let media: Media
    public let size: Int64
    public let modified: Date
    public let locallyAvailable: Bool
    public let pending: Bool
    public let trashed: Bool

    public init(
      id: String, path: [String], media: Media, size: Int64, modified: Date,
      locallyAvailable: Bool, pending: Bool = false, trashed: Bool = false
    ) {
      self.id = id
      self.path = path
      self.media = media
      self.size = size
      self.modified = modified
      self.locallyAvailable = locallyAvailable
      self.pending = pending
      self.trashed = trashed
    }

    func eligible(activatedAt: Date, now: Date) -> Bool {
      guard media != .other, locallyAvailable, !pending, !trashed, size > 0,
        modified > activatedAt, modified <= now, modified.timeIntervalSinceReferenceDate.isFinite,
        !id.isEmpty, id.utf8.count <= 4_096, path.count == 1, let name = path.first,
        name.utf16.count <= 255, !name.isEmpty,
        !name.lowercased().hasPrefix(".pending-"), !name.lowercased().hasPrefix(".trashed-"),
        (try? EndpointPolicy.validateName(name)) != nil
      else { return false }
      return true
    }
  }

  /// Both clock values must be captured during the same process epoch.
  public struct Scan: Sendable {
    public let selection: Selection
    public let processEpoch: UUID
    public let elapsedMilliseconds: Int64
    public let observedAt: Date
    let files: [File]

    public init(
      selection: Selection, processEpoch: UUID, elapsedMilliseconds: Int64,
      observedAt: Date, files: [File]
    ) throws {
      guard elapsedMilliseconds >= 0, observedAt.timeIntervalSinceReferenceDate.isFinite,
        observedAt >= selection.activatedAt
      else { throw Failure.invalidScan }
      var eligible: [File] = []
      var ids = Set<Data>()
      var names = Set<Data>()
      for file in files where file.eligible(activatedAt: selection.activatedAt, now: observedAt) {
        guard ids.insert(Data(file.id.utf8)).inserted,
          names.insert(Data(file.path[0].utf8)).inserted
        else { throw Failure.duplicateIdentity }
        guard eligible.count < observationLimit else { throw Failure.observationLimit }
        eligible.append(file)
      }
      self.selection = selection
      self.processEpoch = processEpoch
      self.elapsedMilliseconds = elapsedMilliseconds
      self.observedAt = observedAt
      self.files = eligible
    }
  }

  /// Candidates are for explicit review. Recheck the current selection, live vault
  /// session, coordinated source identity and destination before preparing any upload.
  public static func candidates(
    previous: Scan?, current: Scan, selection: Selection,
    excluding acceptedIDs: Set<Data> = []
  ) throws -> [File] {
    let stable = try settled(previous: previous, current: current, selection: selection)
    return Array(stable.lazy.filter { !acceptedIDs.contains(Data($0.id.utf8)) }.prefix(reviewLimit))
  }

  /// Keep a fixed display order for one foreground review. An occupied first
  /// page must not hide later arrivals. No page can authorize a transfer.
  public struct ReviewPages: Sendable {
    private let selection: Selection
    private let settledFiles: [File]
    private let elapsed: Int64
    private let observedAt: Date
    public let processEpoch: UUID
    public var count: Int { max(1, (settledFiles.count + reviewLimit - 1) / reviewLimit) }

    public init(previous: Scan, current: Scan, selection: Selection) throws {
      self.selection = selection
      settledFiles = try settled(previous: previous, current: current, selection: selection)
      elapsed = current.elapsedMilliseconds
      observedAt = current.observedAt
      processEpoch = current.processEpoch
    }

    public func files(on page: Int, checking scan: Scan) throws -> [File] {
      guard (0..<count).contains(page), selection.matches(scan.selection),
        scan.processEpoch == processEpoch, scan.elapsedMilliseconds >= elapsed,
        scan.observedAt >= observedAt
      else { throw Failure.changedSelection }
      let current = Dictionary(uniqueKeysWithValues: scan.files.map { (Data($0.id.utf8), $0) })
      let files = settledFiles.dropFirst(page * reviewLimit).prefix(reviewLimit)
      for file in files {
        guard let fresh = current[Data(file.id.utf8)], sameFile(file, fresh) else {
          throw Failure.changedSelection
        }
      }
      return Array(files)
    }
  }

  private static func sameFile(_ lhs: File, _ rhs: File) -> Bool {
    // Swift String equality alone would fold distinct provider byte spellings.
    lhs == rhs && lhs.path[0].utf8.elementsEqual(rhs.path[0].utf8)
  }

  private static func settled(previous: Scan?, current: Scan, selection: Selection) throws -> [File]
  {
    guard current.selection.matches(selection) else { throw Failure.changedSelection }
    guard let previous, previous.selection.matches(selection),
      previous.processEpoch == current.processEpoch,
      current.elapsedMilliseconds >= previous.elapsedMilliseconds,
      current.elapsedMilliseconds - previous.elapsedMilliseconds >= settleMilliseconds,
      current.observedAt >= previous.observedAt
    else { return [] }
    let prior = Dictionary(uniqueKeysWithValues: previous.files.map { (Data($0.id.utf8), $0) })
    return current.files.filter { file in
      guard let old = prior[Data(file.id.utf8)] else { return false }
      return sameFile(old, file)
    }
  }
}
