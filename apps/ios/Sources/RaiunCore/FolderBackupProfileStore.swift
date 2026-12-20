import CryptoKit
import Foundation

public enum FolderBackupProfileError: Error, Equatable, LocalizedError, Sendable {
  case invalidProfile, changed, destinationNeedsConfirmation, storage

  public var errorDescription: String? {
    switch self {
    case .invalidProfile: "The backup settings could not be read. Open the backup to check them."
    case .changed: "The backup settings changed. Reopen them before saving."
    case .destinationNeedsConfirmation: "Confirm the backup destination in Files before running it."
    case .storage: "The backup settings could not be saved. Unlock Raiun and check device storage."
    }
  }
}

/// Preferences identify a destination for later verification against current
/// Graph/DAV state. A saved profile alone grants no server or file-body access.
public struct FolderBackupProfile: Codable, Identifiable, Sendable {
  public let id: UUID
  public let name: String
  public let source: FolderBackupSource
  public let space: CloudSpace
  public let destination: URL
  public let destinationItemID: String?
  public let exclusions: String
  public let dateOrganization: String
  public let timeZoneIdentifier: String
  public let paused: Bool
  public let mediaType: FolderBackupMediaType
  public let unmeteredOnly: Bool
  private var initialBackupMode: InitialBackup? = nil
  private var initialBackupBaseline: [Data]? = nil
  private var initialBackupChangePrepared = false
  public var initialBackup: InitialBackup { initialBackupMode ?? .allFiles }
  fileprivate var mediaTypeWasPresent = true
  // An absent flag in an older profile means there is no pending review.
  private var pendingReview: Bool? = nil

  public var needsReview: Bool { pendingReview == true }

  public init(
    id: UUID = UUID(), name: String, source: FolderBackupSource, space: CloudSpace,
    destination: URL, destinationItemID: String? = nil, exclusions: String,
    dateOrganization: String, timeZoneIdentifier: String,
    paused: Bool = false, mediaType: FolderBackupMediaType = .allFiles,
    unmeteredOnly: Bool = false
  ) {
    self.id = id
    self.name = name
    self.source = source
    self.space = space
    self.destination = destination
    self.destinationItemID = destinationItemID
    self.exclusions = exclusions
    self.dateOrganization = dateOrganization
    self.timeZoneIdentifier = timeZoneIdentifier
    self.paused = paused
    self.mediaType = mediaType
    self.unmeteredOnly = unmeteredOnly
  }

  enum CodingKeys: String, CodingKey {
    case id, name, source, space, destination, destinationItemID, exclusions
    case dateOrganization, timeZoneIdentifier, paused, pendingReview, mediaType, unmeteredOnly
    case initialBackupMode = "initialBackup"
    case initialBackupBaseline
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try values.decode(UUID.self, forKey: .id),
      name: try values.decode(String.self, forKey: .name),
      source: try values.decode(FolderBackupSource.self, forKey: .source),
      space: try values.decode(CloudSpace.self, forKey: .space),
      destination: try values.decode(URL.self, forKey: .destination),
      destinationItemID: try values.decodeIfPresent(String.self, forKey: .destinationItemID),
      exclusions: try values.decode(String.self, forKey: .exclusions),
      dateOrganization: try values.decode(String.self, forKey: .dateOrganization),
      timeZoneIdentifier: try values.decode(String.self, forKey: .timeZoneIdentifier),
      paused: try values.decode(Bool.self, forKey: .paused),
      mediaType: values.contains(.mediaType)
        ? try values.decode(FolderBackupMediaType.self, forKey: .mediaType) : .allFiles,
      unmeteredOnly: values.contains(.unmeteredOnly)
        ? try values.decode(Bool.self, forKey: .unmeteredOnly) : false)
    pendingReview = try values.decodeIfPresent(Bool.self, forKey: .pendingReview)
    initialBackupMode =
      values.contains(.initialBackupMode)
      ? try values.decode(InitialBackup.self, forKey: .initialBackupMode) : nil
    initialBackupBaseline = try values.decodeIfPresent([Data].self, forKey: .initialBackupBaseline)
    try validateInitialBackup()
    mediaTypeWasPresent = values.contains(.mediaType)
  }

  /// Call away from the UI. A new-files baseline includes every eligible regular
  /// source path, even when the current media or exclusion settings omit it.
  public func preparingInitialBackup(_ mode: InitialBackup, account: CloudAccount) throws -> Self {
    try validate(for: account)
    guard mode != initialBackup else { return self }
    var result = self
    if mode == .newFilesOnly {
      let inventory = try source.inventory(account: account) { _, _ in false }
      result.initialBackupBaseline = try Self.baseline(for: inventory)
    } else {
      result.initialBackupBaseline = nil
    }
    result.initialBackupMode = mode
    result.initialBackupChangePrepared = true
    return result.requiringReview(true)
  }

  static func pathIdentity(_ path: [String]) throws -> Data {
    guard (1...FolderBackupSource.maximumDepth).contains(path.count) else {
      throw FolderBackupSourceError.incompleteInventory
    }
    var bytes = Data()
    for component in path {
      try EndpointPolicy.validateName(component)
      bytes.append(contentsOf: "\(component.utf8.count):".utf8)
      bytes.append(contentsOf: component.utf8)
    }
    return Data(SHA256.hash(data: bytes))
  }

  static func baseline(for inventory: FolderBackupInventory) throws -> [Data] {
    guard inventory.files.count <= FolderBackupSource.maximumEntries else {
      throw FolderBackupSourceError.inventoryLimit
    }
    var identities = Set<Data>()
    for file in inventory.files {
      try Task.checkCancellation()
      guard identities.insert(try pathIdentity(file.relativePath)).inserted else {
        throw FolderBackupSourceError.incompleteInventory
      }
    }
    return identities.sorted { $0.lexicographicallyPrecedes($1) }
  }

  func initialBackupPaths() throws -> Set<Data> {
    try validateInitialBackup()
    return Set(initialBackupBaseline ?? [])
  }

  private func validateInitialBackup() throws {
    if initialBackup == .newFilesOnly {
      guard let baseline = initialBackupBaseline,
        baseline.count <= FolderBackupSource.maximumEntries,
        baseline.allSatisfy({ $0.count == 32 }), Set(baseline).count == baseline.count
      else { throw FolderBackupProfileError.invalidProfile }
    } else if initialBackupBaseline != nil {
      throw FolderBackupProfileError.invalidProfile
    }
  }

  private func preservingInitialBackup(from profile: Self) -> Self {
    var result = self
    result.initialBackupMode = profile.initialBackupMode
    result.initialBackupBaseline = profile.initialBackupBaseline
    result.initialBackupChangePrepared = profile.initialBackupChangePrepared
    return result
  }

  fileprivate func preservesBaseline(of previous: Self) -> Bool {
    if previous.initialBackup != initialBackup {
      return initialBackupChangePrepared && source.matchesBinding(previous.source)
    }
    guard initialBackup != .allFiles else { return true }
    return initialBackupBaseline == previous.initialBackupBaseline
      && source.matchesBinding(previous.source)
  }

  func withMediaType(_ value: FolderBackupMediaType) -> Self {
    guard value != mediaType else { return self }
    return Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: destinationItemID, exclusions: exclusions,
      dateOrganization: dateOrganization, timeZoneIdentifier: timeZoneIdentifier,
      paused: paused, mediaType: value, unmeteredOnly: unmeteredOnly
    ).preservingInitialBackup(from: self).requiringReview(true)
  }

  /// Changes exclusion rules without rebinding the protected source or destination.
  func withExclusions(_ value: String) throws -> Self {
    _ = try BackupExclusions(patterns: value)
    guard !value.utf8.elementsEqual(exclusions.utf8) else { return self }
    return Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: destinationItemID, exclusions: value,
      dateOrganization: dateOrganization, timeZoneIdentifier: timeZoneIdentifier, paused: paused,
      mediaType: mediaType, unmeteredOnly: unmeteredOnly
    ).preservingInitialBackup(from: self).requiringReview(true)
  }

  func withDateOrganization(_ value: String) throws -> Self {
    guard let timeZone = TimeZone(identifier: timeZoneIdentifier) else {
      throw FolderBackupProfileError.invalidProfile
    }
    try Self.validateDateOrganization(value, timeZone: timeZone)
    guard !value.utf8.elementsEqual(dateOrganization.utf8) else { return self }
    return Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: destinationItemID, exclusions: exclusions,
      dateOrganization: value, timeZoneIdentifier: timeZoneIdentifier, paused: paused,
      mediaType: mediaType, unmeteredOnly: unmeteredOnly
    ).preservingInitialBackup(from: self).requiringReview(true)
  }

  public func withPaused(_ value: Bool) -> Self {
    Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: destinationItemID, exclusions: exclusions,
      dateOrganization: dateOrganization,
      timeZoneIdentifier: timeZoneIdentifier, paused: value, mediaType: mediaType,
      unmeteredOnly: unmeteredOnly
    ).preservingInitialBackup(from: self).requiringReview(needsReview)
  }

  public func confirmingDestination(itemID: String) -> Self {
    Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: itemID, exclusions: exclusions, dateOrganization: dateOrganization,
      timeZoneIdentifier: timeZoneIdentifier, paused: paused, mediaType: mediaType,
      unmeteredOnly: unmeteredOnly
    ).preservingInitialBackup(from: self).requiringReview(needsReview)
  }

  func withUnmeteredOnly(_ value: Bool) -> Self {
    guard value != unmeteredOnly else { return self }
    return Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: destinationItemID, exclusions: exclusions,
      dateOrganization: dateOrganization, timeZoneIdentifier: timeZoneIdentifier,
      paused: paused, mediaType: mediaType, unmeteredOnly: value
    ).preservingInitialBackup(from: self).requiringReview(true)
  }

  fileprivate func requiringReview(_ required: Bool) -> Self {
    var profile = self
    profile.pendingReview = required ? true : nil
    return profile
  }

  func validate(for account: CloudAccount) throws {
    do {
      try validateInitialBackup()
      guard Self.label(name, maximum: 255), Self.label(space.id, maximum: 4_096),
        Self.label(space.rootItemID, maximum: 4_096), Self.label(space.name, maximum: 4_096),
        destinationItemID.map({ Self.label($0, maximum: 4_096) }) ?? true,
        destination.absoluteString.utf8.count <= 16_384,
        space.davRoot.absoluteString.utf8.count <= 16_384,
        timeZoneIdentifier.utf8.count <= 128,
        let timeZone = TimeZone(identifier: timeZoneIdentifier)
      else { throw FolderBackupProfileError.invalidProfile }
      try source.validateBinding(for: account)
      try EndpointPolicy(server: account.server).resource(destination, in: space.davRoot)
      _ = try BackupExclusions(patterns: exclusions)
      try Self.validateDateOrganization(dateOrganization, timeZone: timeZone)
    } catch { throw FolderBackupProfileError.invalidProfile }
  }

  private static func validateDateOrganization(_ value: String, timeZone: TimeZone) throws {
    _ = try BackupDestinationPlanner.plan(
      destinationPath: "/", relativeParent: "", filename: "file",
      dateOrganization: value, epochMilliseconds: 1_767_225_600_000, timeZone: timeZone)
  }

  private static func label(_ value: String, maximum: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maximum
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }
}

public struct PhotoBackupSetup: Codable, Equatable, Sendable {
  public let from: Date
  public let through: Date
  public let timeZoneIdentifier: String
  public let dateOrganization: String
  public let mediaType: FolderBackupMediaType
  public let unmeteredOnly: Bool
  public let initialBackup: InitialBackup
  public let baseline: PhotoBackupBaseline?

  public init(
    from: Date, through: Date, timeZoneIdentifier: String,
    dateOrganization: String = "YEAR_MONTH",
    mediaType: FolderBackupMediaType = .allFiles, unmeteredOnly: Bool = false,
    initialBackup: InitialBackup = .allFiles, baseline: PhotoBackupBaseline? = nil
  ) {
    self.from = from
    self.through = through
    self.timeZoneIdentifier = timeZoneIdentifier
    self.dateOrganization = dateOrganization
    self.mediaType = mediaType
    self.unmeteredOnly = unmeteredOnly
    self.initialBackup = initialBackup
    self.baseline = baseline
  }

  private enum CodingKeys: String, CodingKey {
    case from, through, timeZoneIdentifier, dateOrganization, mediaType, unmeteredOnly
    case initialBackup, baseline
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    from = try container.decode(Date.self, forKey: .from)
    through = try container.decode(Date.self, forKey: .through)
    timeZoneIdentifier = try container.decode(String.self, forKey: .timeZoneIdentifier)
    dateOrganization =
      container.contains(.dateOrganization)
      ? try container.decode(String.self, forKey: .dateOrganization) : "YEAR_MONTH"
    mediaType =
      container.contains(.mediaType)
      ? try container.decode(FolderBackupMediaType.self, forKey: .mediaType) : .allFiles
    unmeteredOnly =
      container.contains(.unmeteredOnly)
      ? try container.decode(Bool.self, forKey: .unmeteredOnly) : false
    initialBackup =
      container.contains(.initialBackup)
      ? try container.decode(InitialBackup.self, forKey: .initialBackup) : .allFiles
    baseline = try container.decodeIfPresent(PhotoBackupBaseline.self, forKey: .baseline)
    try Self.validateBaseline(initialBackup, baseline: baseline, mediaType: mediaType)
    try Self.validateDateOrganization(dateOrganization, timeZoneIdentifier: timeZoneIdentifier)
  }

  fileprivate func validate() throws {
    try Self.validateBaseline(initialBackup, baseline: baseline, mediaType: mediaType)
    try Self.validateDateOrganization(dateOrganization, timeZoneIdentifier: timeZoneIdentifier)
  }

  private static func validateBaseline(
    _ mode: InitialBackup, baseline: PhotoBackupBaseline?, mediaType: FolderBackupMediaType
  ) throws {
    if let baseline, baseline.mediaType != mediaType {
      throw FolderBackupProfileError.invalidProfile
    }
    if (mode == .newFilesOnly) != (baseline != nil) {
      throw FolderBackupProfileError.invalidProfile
    }
  }

  private static func validateDateOrganization(_ value: String, timeZoneIdentifier: String) throws {
    guard let timeZone = TimeZone(identifier: timeZoneIdentifier) else {
      throw FolderBackupProfileError.invalidProfile
    }
    do {
      _ = try BackupDestinationPlanner.plan(
        destinationPath: "/", relativeParent: "", filename: "file",
        dateOrganization: value, epochMilliseconds: 1_767_225_600_000, timeZone: timeZone)
    } catch {
      throw FolderBackupProfileError.invalidProfile
    }
  }
}

private struct BoundPhotoBackupSetup: Codable, Sendable {
  let destination: Data
  let setup: PhotoBackupSetup

  func validate() throws {
    guard destination.count == 32, setup.from.timeIntervalSinceReferenceDate.isFinite,
      setup.through.timeIntervalSinceReferenceDate.isFinite,
      (0...TimeInterval(32 * 86_400)).contains(setup.through.timeIntervalSince(setup.from)),
      setup.timeZoneIdentifier.utf8.count <= 128,
      TimeZone(identifier: setup.timeZoneIdentifier) != nil
    else { throw FolderBackupProfileError.invalidProfile }
    try setup.validate()
  }
}

public struct SavedFolderBackupProfiles: Sendable {
  public let revision: UUID?
  public let profiles: [FolderBackupProfile]
  fileprivate let photoBackup: BoundPhotoBackupSetup?
}

/// The caller supplies Raiun's private Library and serializes operations on the
/// main actor. Folder bookmarks remain in an atomic protected local record.
@MainActor
public struct FolderBackupProfileStore {
  private static let maximumProfiles = 16
  private static let maximumBytes = 2 * 1_024 * 1_024
  private let library: URL
  private let files = FileManager.default

  private struct Record: Codable {
    let version: Int
    let accountID: String
    let server: URL
    let revision: UUID
    let profiles: [FolderBackupProfile]
    let photoBackup: BoundPhotoBackupSetup?
  }

  public init(library: URL) { self.library = library }

  public func read(for account: CloudAccount) throws -> SavedFolderBackupProfiles {
    try EndpointPolicy.validate(account.server)
    let leaf = try path(for: account.id, create: false)
    guard let attributes = try attributes(leaf) else {
      return SavedFolderBackupProfiles(revision: nil, profiles: [], photoBackup: nil)
    }
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let length = (attributes[.size] as? NSNumber)?.intValue,
      (1...Self.maximumBytes).contains(length)
    else { throw FolderBackupProfileError.invalidProfile }
    do {
      let bytes = try Data(contentsOf: leaf)
      guard bytes.count == length else { throw FolderBackupProfileError.invalidProfile }
      let record = try JSONDecoder().decode(Record.self, from: bytes)
      guard [1, 2, 3].contains(record.version),
        (record.version == 3)
          == Self.requiresInitialBackupSupport(record.profiles, record.photoBackup),
        record.version == 1
          ? record.profiles.allSatisfy({ $0.mediaType == .allFiles })
          : record.profiles.allSatisfy(\.mediaTypeWasPresent),
        record.accountID.utf8.elementsEqual(account.id.utf8),
        record.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
      else { throw FolderBackupProfileError.invalidProfile }
      try validate(record.profiles, account: account)
      try record.photoBackup?.validate()
      return SavedFolderBackupProfiles(
        revision: record.revision, profiles: record.profiles, photoBackup: record.photoBackup)
    } catch { throw FolderBackupProfileError.invalidProfile }
  }

  @discardableResult
  public func write(
    _ profiles: [FolderBackupProfile], for account: CloudAccount, expectedRevision: UUID?
  ) throws -> SavedFolderBackupProfiles {
    try validate(profiles, account: account)
    let current = try read(for: account)
    guard current.revision == expectedRevision else { throw FolderBackupProfileError.changed }
    for previous in current.profiles {
      if let replacement = profiles.first(where: { $0.id == previous.id }),
        !replacement.preservesBaseline(of: previous)
      {
        throw FolderBackupProfileError.changed
      }
    }
    return try persist(
      profiles, photoBackup: current.photoBackup, for: account, revision: UUID())
  }

  public func updateExclusions(
    _ value: String, profileID: UUID, for account: CloudAccount, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let snapshot = try read(for: account)
    guard snapshot.revision == expectedRevision,
      let profile = snapshot.profiles.first(where: { $0.id == profileID })
    else { throw FolderBackupProfileError.changed }
    // The editor supplies only rules and an identity, never a replacement grant or folder.
    let replacement = try profile.withExclusions(value)
    guard !value.utf8.elementsEqual(profile.exclusions.utf8) else { return snapshot }
    return try write(
      snapshot.profiles.map { $0.id == profileID ? replacement : $0 },
      for: account, expectedRevision: expectedRevision)
  }

  public func updateMediaType(
    _ value: FolderBackupMediaType, profileID: UUID, for account: CloudAccount,
    expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let snapshot = try read(for: account)
    guard snapshot.revision == expectedRevision,
      let profile = snapshot.profiles.first(where: { $0.id == profileID })
    else { throw FolderBackupProfileError.changed }
    guard value != profile.mediaType else { return snapshot }
    return try write(
      snapshot.profiles.map { $0.id == profileID ? $0.withMediaType(value) : $0 },
      for: account, expectedRevision: expectedRevision)
  }

  public func updateUnmeteredOnly(
    _ value: Bool, profileID: UUID, for account: CloudAccount, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let snapshot = try read(for: account)
    guard snapshot.revision == expectedRevision,
      let profile = snapshot.profiles.first(where: { $0.id == profileID })
    else { throw FolderBackupProfileError.changed }
    guard profile.unmeteredOnly != value else { return snapshot }
    return try write(
      snapshot.profiles.map { $0.id == profileID ? $0.withUnmeteredOnly(value) : $0 },
      for: account, expectedRevision: expectedRevision)
  }

  public func updateDateOrganization(
    _ value: String, profileID: UUID, for account: CloudAccount, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let snapshot = try read(for: account)
    guard snapshot.revision == expectedRevision,
      let profile = snapshot.profiles.first(where: { $0.id == profileID })
    else { throw FolderBackupProfileError.changed }
    let replacement = try profile.withDateOrganization(value)
    guard !value.utf8.elementsEqual(profile.dateOrganization.utf8) else { return snapshot }
    return try write(
      snapshot.profiles.map { $0.id == profileID ? replacement : $0 },
      for: account, expectedRevision: expectedRevision)
  }

  public func photoBackupSetup(
    for account: CloudAccount, space: CloudSpace, folder: URL, itemID: String
  ) throws -> PhotoBackupSetup? {
    let binding = try photoBackupBinding(account, space: space, folder: folder, itemID: itemID)
    let saved = try read(for: account).photoBackup
    return saved?.destination == binding ? saved?.setup : nil
  }

  public func setPhotoBackupSetup(
    _ setup: PhotoBackupSetup?, for account: CloudAccount, space: CloudSpace, folder: URL,
    itemID: String
  ) throws {
    let binding = try photoBackupBinding(account, space: space, folder: folder, itemID: itemID)
    let current = try read(for: account)
    guard setup != nil || current.photoBackup?.destination == binding else { return }
    let saved = setup.map { BoundPhotoBackupSetup(destination: binding, setup: $0) }
    try saved?.validate()
    // Camera settings do not change the folder profile revision.
    _ = try persist(
      current.profiles, photoBackup: saved, for: account, revision: current.revision ?? UUID())
  }

  private func photoBackupBinding(
    _ account: CloudAccount, space: CloudSpace, folder: URL, itemID: String
  ) throws -> Data {
    try EndpointPolicy(server: account.server).resource(folder, in: space.davRoot)
    // Length-prefixed bytes keep distinct remote identities distinct, including Unicode spellings.
    var bytes = Data()
    let components = [
      space.id, space.rootItemID, space.davRoot.absoluteString, folder.absoluteString, itemID,
    ]
    for value in components {
      guard !value.isEmpty, value.utf8.count <= 16_384 else {
        throw FolderBackupProfileError.invalidProfile
      }
      bytes.append(contentsOf: "\(value.utf8.count):".utf8)
      bytes.append(contentsOf: value.utf8)
    }
    return Data(SHA256.hash(data: bytes))
  }

  // Older readers would silently treat a restricted source as All files.
  private static func requiresInitialBackupSupport(
    _ profiles: [FolderBackupProfile], _ photoBackup: BoundPhotoBackupSetup?
  ) -> Bool {
    profiles.contains { $0.initialBackup != .allFiles }
      || (photoBackup?.setup.initialBackup ?? .allFiles) != .allFiles
  }

  private func persist(
    _ profiles: [FolderBackupProfile], photoBackup: BoundPhotoBackupSetup?,
    for account: CloudAccount, revision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let record = Record(
      version: Self.requiresInitialBackupSupport(profiles, photoBackup) ? 3 : 2,
      accountID: account.id, server: account.server,
      revision: revision, profiles: profiles, photoBackup: photoBackup)
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= Self.maximumBytes else { throw FolderBackupProfileError.invalidProfile }
    do {
      let leaf = try path(for: account.id, create: true)
      try bytes.write(to: leaf, options: [.atomic, .completeFileProtection])
    } catch { throw FolderBackupProfileError.storage }
    return SavedFolderBackupProfiles(
      revision: revision, profiles: profiles, photoBackup: photoBackup)
  }

  @discardableResult
  public func setReviewRequired(
    _ required: Bool, profileID: UUID, for account: CloudAccount, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let snapshot = try read(for: account)
    guard snapshot.revision == expectedRevision,
      let profile = snapshot.profiles.first(where: { $0.id == profileID })
    else { throw FolderBackupProfileError.changed }
    if required {
      guard !profile.paused else { throw FolderBackupPreparationError.paused }
      guard profile.destinationItemID != nil else {
        throw FolderBackupProfileError.destinationNeedsConfirmation
      }
    } else if !profile.needsReview {
      return snapshot
    }
    return try write(
      snapshot.profiles.map { $0.id == profileID ? $0.requiringReview(required) : $0 },
      for: account, expectedRevision: expectedRevision)
  }

  public func removeAccount(_ id: String) throws {
    try removeSyncPairs(accountID: id)
    let leaf = try path(for: id, create: false)
    guard let attributes = try attributes(leaf) else { return }
    guard attributes[.type] as? FileAttributeType == .typeRegular else {
      throw FolderBackupProfileError.invalidProfile
    }
    try files.removeItem(at: leaf)
  }

  private func validate(_ profiles: [FolderBackupProfile], account: CloudAccount) throws {
    guard profiles.count <= Self.maximumProfiles,
      Set(profiles.map(\.id)).count == profiles.count
    else { throw FolderBackupProfileError.invalidProfile }
    for profile in profiles {
      try profile.validate(for: account)
    }
  }

  func path(for id: String, create: Bool) throws -> URL {
    guard UUID(uuidString: id) != nil, library.isFileURL,
      try attributes(library)?[.type] as? FileAttributeType == .typeDirectory
    else { throw FolderBackupProfileError.invalidProfile }
    var directory = library.appendingPathComponent("FolderBackups", isDirectory: true)
    if let entry = try attributes(directory) {
      guard entry[.type] as? FileAttributeType == .typeDirectory else {
        throw FolderBackupProfileError.invalidProfile
      }
    } else if create {
      try files.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700])
    }
    if create {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try directory.setResourceValues(values)
    }
    let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(digest + ".json")
  }

  func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
    do { return try files.attributesOfItem(atPath: url.path) } catch {
      let failure = error as NSError
      if failure.domain == NSCocoaErrorDomain
        && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)
      {
        return nil
      }
      throw FolderBackupProfileError.storage
    }
  }
}
