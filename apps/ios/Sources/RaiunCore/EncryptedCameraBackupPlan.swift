import CryptoKit
import Foundation

/// Foreground review planning only. A selection grants no file or server access.
public enum EncryptedCameraBackupPlan {
  public static let observationLimit = 2_048
  public static let reviewLimit = 16
  public static let settleMilliseconds: Int64 = 10_000

  public enum Failure: Error, Equatable, Sendable {
    case invalidSelection, invalidScan, duplicateIdentity, observationLimit, changedSelection
    case changedSource
  }

  /// Create a new activation on each explicit enable or destination/source change.
  /// The source ID identifies one approved Files or Photos source.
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

  /// Opaque evidence of the exact selected profile and grant. No bookmark is
  /// duplicated into the camera setup and no Files access is granted by this value.
  public struct SourceGrant: Sendable {
    let sourceID: UUID
    fileprivate let digest: Data
    fileprivate let accountID: String
    fileprivate let server: String

    init(sourceID: UUID, account: CloudAccount, bookmark: Data) {
      self.sourceID = sourceID
      accountID = account.id
      server = account.server.absoluteString
      var data = Data("raiun-vault-camera-grant-v2".utf8)
      for field in [
        Data(accountID.utf8), Data(server.utf8), Data(sourceID.uuidString.utf8), bookmark,
      ] {
        data.append(contentsOf: "\(field.count):".utf8)
        data.append(field)
      }
      digest = Data(SHA256.hash(data: data))
    }

    fileprivate func matches(_ account: CloudAccount) -> Bool {
      accountID.utf8.elementsEqual(account.id.utf8)
        && server.utf8.elementsEqual(account.server.absoluteString.utf8)
    }
  }

  /// A directly picked folder belongs only to camera review. Existing ordinary
  /// profiles are referenced by ID and never copied into this record.
  public struct PickedFolder: Codable, Sendable, Equatable {
    public let folder: FolderBackupSource
    public let name: String

    public init(folder: FolderBackupSource, name: String) throws {
      guard Self.validName(name) else { throw Failure.invalidSelection }
      self.folder = folder
      self.name = name
    }

    fileprivate static func validName(_ name: String) -> Bool {
      (1...1_024).contains(name.utf8.count) && !name.contains("/")
        && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.folder.matchesBinding(rhs.folder)
    }
  }

  /// The setup alone never grants a vault session. Rebind to a fresh listing,
  /// account and folder identity on every review.
  public struct Setup: Equatable, Sendable {
    // Allow a 64 KiB bookmark encoded in the sealed record, plus routing metadata.
    public static let maximumStoredBytes = 112 * 1_024

    private struct Record: Codable, Sendable, Equatable {
      let activationID: UUID
      let activatedAt: Date
      let sourceID: UUID
      let profileRevision: UUID?
      let destinationDigest: Data
      let version: Int?
      let grantDigest: Data?
      let folderDigest: Data?

      var picked: PickedFolder? = nil
      var photoCursor: PhotoBackupPageCursor? = nil
      var schedule: EncryptedCameraSchedule? = nil

      var validSource: Bool {
        if let schedule {
          guard version != nil, schedule.valid(for: destinationDigest) else { return false }
        }
        if version == 4 {
          return picked == nil && profileRevision == nil && grantDigest == nil
            && folderDigest == nil
        }
        guard photoCursor == nil else { return false }
        if let picked {
          guard version == 3, PickedFolder.validName(picked.name) else { return false }
        } else if version == 3 {
          return false
        }
        return sourceFieldsValid
      }

      private var sourceFieldsValid: Bool {
        switch version {
        case nil: profileRevision != nil && grantDigest == nil && folderDigest == nil
        case 2, 3: profileRevision == nil && grantDigest?.count == 32 && folderDigest?.count == 32
        default: false
        }
      }
    }

    private let record: Record
    private let binding: Data
    var activationID: UUID { record.activationID }
    public var sourceID: UUID { record.sourceID }
    public var activatedAt: Date { record.activatedAt }
    public var canPrepareUpload: Bool { record.folderDigest != nil || usesPhotos }
    public var usesPhotos: Bool { record.version == 4 }
    public var photoCursor: PhotoBackupPageCursor? { record.photoCursor }

    public var schedule: EncryptedCameraSchedule? { record.schedule }

    /// A replacement setup starts with no consent, even for the same source.
    public func scheduling(on route: [EncryptedDirectory], proof: Data) throws -> Self {
      guard canPrepareUpload, schedule == nil else { throw Failure.invalidSelection }
      var updated = record
      updated.schedule = try EncryptedCameraSchedule(
        route: route, proof: proof, destination: record.destinationDigest)
      return Self(record: updated, binding: binding)
    }

    public func stoppingSchedule() -> Self {
      var updated = record
      updated.schedule = nil
      return Self(record: updated, binding: binding)
    }

    private init(record: Record, binding: Data) {
      self.record = record
      self.binding = binding
    }

    private var storedLimit: Int {
      // At most 32 authenticated path fingerprints. Keep legacy sizes unchanged.
      record.picked != nil ? Self.maximumStoredBytes : (record.schedule == nil ? 1_024 : 4_096)
    }

    /// Only the destination and cutoff are saved. Every review still requires
    /// full Photos authorization and a fresh unlocked vault session.
    public init(
      photosAfter cutoff: Date, account: CloudAccount,
      destination: EncryptedDirectory, proof: Data
    ) throws {
      guard !account.id.isEmpty, !proof.isEmpty else { throw Failure.invalidSelection }
      let plan = try Selection(
        activationID: UUID(), activatedAt: cutoff, sourceID: UUID(),
        account: account, destination: destination)
      binding = Self.binding(account.id)
      record = Record(
        activationID: plan.activationID, activatedAt: cutoff, sourceID: plan.sourceID,
        profileRevision: nil,
        destinationDigest: EncryptedOfflineFileIdentity.directoryFingerprint(
          destination, proof: proof),
        version: 4, grantDigest: nil, folderDigest: nil)
    }

    public func photoSelection(account: CloudAccount, destination: EncryptedDirectory, proof: Data)
      throws -> Selection
    {
      guard usesPhotos, binding == Self.binding(account.id), !proof.isEmpty,
        record.destinationDigest
          == EncryptedOfflineFileIdentity.directoryFingerprint(destination, proof: proof)
      else { throw Failure.changedSelection }
      return try Selection(
        activationID: activationID, activatedAt: activatedAt, sourceID: sourceID,
        account: account, destination: destination)
    }

    private init(advancing setup: Self, to cursor: PhotoBackupPageCursor?) {
      var updated = setup.record
      updated.photoCursor = cursor
      record = updated
      binding = setup.binding
    }

    public func advancing(after page: EncryptedPhotoPage) throws -> Self {
      guard usesPhotos, page.setup == self else { throw Failure.changedSelection }
      return Self(advancing: self, to: page.hasMore ? page.last : nil)
    }

    public func uploadID(for file: File) -> EncryptedCameraUploadID {
      return uploadID(forIdentity: file.id)
    }

    func uploadID(forIdentity identity: String) -> EncryptedCameraUploadID {
      var data = Data("raiun-camera-upload-id-v1/".utf8)
      data.append(record.destinationDigest)
      data.append(contentsOf: identity.utf8)
      return EncryptedCameraUploadID(digest: Data(SHA256.hash(data: data)))
    }

    // The original shape remains decodable. New approvals must bind the Files grant.
    init(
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
          destination, proof: proof), version: nil, grantDigest: nil, folderDigest: nil)
    }

    public init(
      grant: SourceGrant, folderDigest: Data, activatedAt: Date, account: CloudAccount,
      destination: EncryptedDirectory, proof: Data, picked: PickedFolder? = nil
    ) throws {
      if let picked {
        let actual = try picked.folder.cameraGrant(sourceID: grant.sourceID, account: account)
        guard actual.digest == grant.digest, PickedFolder.validName(picked.name) else {
          throw Failure.changedSource
        }
      }
      guard grant.matches(account), folderDigest.count == 32, !proof.isEmpty, !account.id.isEmpty
      else { throw Failure.invalidSelection }
      let selection = try Selection(
        activationID: UUID(), activatedAt: activatedAt, sourceID: grant.sourceID, account: account,
        destination: destination)
      binding = Self.binding(account.id)
      record = Record(
        activationID: selection.activationID, activatedAt: activatedAt, sourceID: grant.sourceID,
        profileRevision: nil,
        destinationDigest: EncryptedOfflineFileIdentity.directoryFingerprint(
          destination, proof: proof),
        version: picked == nil ? 2 : 3, grantDigest: grant.digest, folderDigest: folderDigest,
        picked: picked)
    }

    public func pickedFolder(account: CloudAccount) throws -> PickedFolder? {
      guard let picked = record.picked else { return nil }
      let grant = try picked.folder.cameraGrant(sourceID: sourceID, account: account)
      try requireSource(profileRevision: nil, grant: grant, account: account)
      return picked
    }

    public func requireSource(
      profileRevision: UUID?, grant: SourceGrant?, account: CloudAccount
    ) throws {
      guard !usesPhotos, record.picked != nil || profileRevision != nil,
        binding == Self.binding(account.id)
      else {
        throw Failure.changedSource
      }
      if let grant {
        guard grant.sourceID == sourceID, grant.matches(account) else {
          throw Failure.changedSource
        }
      }
      if let expected = record.grantDigest {
        guard grant?.digest == expected else { throw Failure.changedSource }
      } else {
        // A legacy record never observed a specific grant. Never silently
        // promote it or reset its cutoff on a profile list change.
        guard profileRevision == record.profileRevision else { throw Failure.changedSource }
      }
    }

    func requireFolder(_ digest: Data) throws {
      if let expected = record.folderDigest, digest != expected { throw Failure.changedSource }
    }

    public func selection(
      profileRevision: UUID?, grant: SourceGrant? = nil, account: CloudAccount,
      destination: EncryptedDirectory,
      proof: Data
    ) throws -> Selection {
      try requireSource(profileRevision: profileRevision, grant: grant, account: account)
      guard !proof.isEmpty,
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
      let encoder = JSONEncoder()
      // Avoid doubling a Base64 bookmark containing repeated slashes.
      encoder.outputFormatting = [.withoutEscapingSlashes]
      let box = try AES.GCM.seal(
        encoder.encode(record), using: key, authenticating: binding)
      guard let bytes = box.combined, bytes.count <= storedLimit else {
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
      guard record.validSource, bytes.count <= storedLimit,
        record.destinationDigest.count == 32,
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
    let changeIdentifier: String?

    public init(
      id: String, path: [String], media: Media, size: Int64, modified: Date,
      locallyAvailable: Bool, pending: Bool = false, trashed: Bool = false,
      changeIdentifier: String? = nil
    ) {
      self.id = id
      self.path = path
      self.media = media
      self.size = size
      self.modified = modified
      self.locallyAvailable = locallyAvailable
      self.pending = pending
      self.trashed = trashed
      self.changeIdentifier = changeIdentifier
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
      // Distinct provider spellings can address the same destination name.
      // Refuse the inventory before any page can offer either spelling.
      var names = Set<String>()
      for file in files where file.eligible(activatedAt: selection.activatedAt, now: observedAt) {
        guard ids.insert(Data(file.id.utf8)).inserted,
          names.insert(FolderSyncReview.foldedName(file.path[0])).inserted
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

    /// Admission to stage one exact row. Server capability and a current vault
    /// session are independently required before reading its content.
    public func confirm(
      _ id: String, on page: Int, checking scan: Scan
    ) throws -> EncryptedCameraSelection {
      guard
        let file = try files(on: page, checking: scan).first(where: {
          $0.id.utf8.elementsEqual(id.utf8)
        }), (1...EncryptedCameraSelection.maximumBytes).contains(file.size)
      else { throw Failure.changedSelection }
      return EncryptedCameraSelection(file: file, plan: selection)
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
