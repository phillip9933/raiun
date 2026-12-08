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
  // An absent flag in an older profile means there is no pending review.
  private var pendingReview: Bool? = nil

  public var needsReview: Bool { pendingReview == true }

  public init(
    id: UUID = UUID(), name: String, source: FolderBackupSource, space: CloudSpace,
    destination: URL, destinationItemID: String? = nil, exclusions: String,
    dateOrganization: String, timeZoneIdentifier: String,
    paused: Bool = false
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
  }

  public func withPaused(_ value: Bool) -> Self {
    Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: destinationItemID, exclusions: exclusions,
      dateOrganization: dateOrganization,
      timeZoneIdentifier: timeZoneIdentifier, paused: value
    ).requiringReview(needsReview)
  }

  public func confirmingDestination(itemID: String) -> Self {
    Self(
      id: id, name: name, source: source, space: space, destination: destination,
      destinationItemID: itemID, exclusions: exclusions, dateOrganization: dateOrganization,
      timeZoneIdentifier: timeZoneIdentifier, paused: paused
    ).requiringReview(needsReview)
  }

  fileprivate func requiringReview(_ required: Bool) -> Self {
    var profile = self
    profile.pendingReview = required ? true : nil
    return profile
  }

  func validate(for account: CloudAccount) throws {
    do {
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
      _ = try BackupDestinationPlanner.plan(
        destinationPath: "", relativeParent: "", filename: "file",
        dateOrganization: dateOrganization,
        epochMilliseconds: 1_767_225_600_000, timeZone: timeZone)
    } catch { throw FolderBackupProfileError.invalidProfile }
  }

  private static func label(_ value: String, maximum: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maximum
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }
}

public struct SavedFolderBackupProfiles: Sendable {
  public let revision: UUID?
  public let profiles: [FolderBackupProfile]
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
  }

  public init(library: URL) { self.library = library }

  public func read(for account: CloudAccount) throws -> SavedFolderBackupProfiles {
    try EndpointPolicy.validate(account.server)
    let leaf = try path(for: account.id, create: false)
    guard let attributes = try attributes(leaf) else {
      return SavedFolderBackupProfiles(revision: nil, profiles: [])
    }
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let length = (attributes[.size] as? NSNumber)?.intValue,
      (1...Self.maximumBytes).contains(length)
    else { throw FolderBackupProfileError.invalidProfile }
    do {
      let bytes = try Data(contentsOf: leaf)
      guard bytes.count == length else { throw FolderBackupProfileError.invalidProfile }
      let record = try JSONDecoder().decode(Record.self, from: bytes)
      guard record.version == 1, record.accountID.utf8.elementsEqual(account.id.utf8),
        record.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
      else { throw FolderBackupProfileError.invalidProfile }
      try validate(record.profiles, account: account)
      return SavedFolderBackupProfiles(revision: record.revision, profiles: record.profiles)
    } catch { throw FolderBackupProfileError.invalidProfile }
  }

  @discardableResult
  public func write(
    _ profiles: [FolderBackupProfile], for account: CloudAccount, expectedRevision: UUID?
  ) throws -> SavedFolderBackupProfiles {
    try validate(profiles, account: account)
    guard try read(for: account).revision == expectedRevision else {
      throw FolderBackupProfileError.changed
    }
    let record = Record(
      version: 1, accountID: account.id, server: account.server,
      revision: UUID(), profiles: profiles)
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= Self.maximumBytes else { throw FolderBackupProfileError.invalidProfile }
    do {
      let leaf = try path(for: account.id, create: true)
      try bytes.write(to: leaf, options: [.atomic, .completeFileProtection])
    } catch { throw FolderBackupProfileError.storage }
    return SavedFolderBackupProfiles(revision: record.revision, profiles: profiles)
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
    try profiles.forEach { try $0.validate(for: account) }
  }

  private func path(for id: String, create: Bool) throws -> URL {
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

  private func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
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
