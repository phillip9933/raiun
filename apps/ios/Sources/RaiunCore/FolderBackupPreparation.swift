import Foundation

public enum FolderBackupPreparationError: Error, Equatable, LocalizedError, Sendable {
  case paused, destinationConflict

  public var errorDescription: String? {
    switch self {
    case .paused: "Resume this backup before checking for files."
    case .destinationConflict: "Multiple backup files or folders map to the same destination."
    }
  }
}

/// A foreground inventory plan for one real folder. The pending destinations
/// still require fresh server authority and conflict checks before any upload.
public struct FolderBackupPreparation: Sendable {
  public struct Candidate: Sendable {
    public let source: FolderBackupFile
    public let destination: URL
    public let usesUndatedFolder: Bool
  }

  public let profileID: UUID
  public let candidates: [Candidate]
  public let excludedEntries: Int
  public let skippedSpecialEntries: Int
  public let filteredFiles: Int
  public let existingAtSetup: Int

  /// Call away from the UI with the current account and an admitted profile.
  public static func inspect(
    _ profile: FolderBackupProfile, account: CloudAccount
  ) throws -> FolderBackupPreparation {
    try Task.checkCancellation()
    guard !profile.paused else { throw FolderBackupPreparationError.paused }
    guard profile.destinationItemID != nil else {
      throw FolderBackupProfileError.destinationNeedsConfirmation
    }
    try profile.validate(for: account)
    let rules = try BackupExclusions(patterns: profile.exclusions)
    let inventory = try profile.source.inventory(account: account) { path, directory in
      try rules.excludes(relativePath: path.joined(separator: "/"), isDirectory: directory)
    }
    return try plan(inventory, profile: profile, account: account)
  }

  static func plan(
    _ inventory: FolderBackupInventory, profile: FolderBackupProfile, account: CloudAccount
  ) throws -> FolderBackupPreparation {
    guard !profile.paused else { throw FolderBackupPreparationError.paused }
    guard let timeZone = TimeZone(identifier: profile.timeZoneIdentifier) else {
      throw FolderBackupProfileError.invalidProfile
    }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(profile.destination, in: profile.space.davRoot)
    let initialPaths = try profile.initialBackupPaths()
    var files = Set<Data>()
    var folders = Set<Data>()
    var candidates: [Candidate] = []
    var filteredFiles = 0
    var existingAtSetup = 0
    for source in inventory.files {
      try Task.checkCancellation()
      if profile.initialBackup == .newFilesOnly,
        initialPaths.contains(try FolderBackupProfile.pathIdentity(source.relativePath))
      {
        existingAtSetup += 1
        continue
      }
      guard profile.mediaType.includes(contentType: source.contentType) else {
        filteredFiles += 1
        continue
      }
      guard let name = source.relativePath.last else {
        throw BackupPlanningError.invalidRelativePath
      }
      let planned = try BackupDestinationPlanner.plan(
        destinationPath: "", relativeParent: source.relativePath.dropLast().joined(separator: "/"),
        filename: name, dateOrganization: profile.dateOrganization,
        epochMilliseconds: try milliseconds(source.lastModified), timeZone: timeZone)

      var parent = profile.destination
      for name in planned.parentSegments {
        parent = parent.appendingPathComponent(name, isDirectory: false)
        let key = Data(parent.absoluteString.utf8)
        guard !files.contains(key) else { throw FolderBackupPreparationError.destinationConflict }
        folders.insert(key)
      }
      let destination = parent.appendingPathComponent(planned.filename)
      try policy.resource(destination, in: profile.space.davRoot, allowRoot: false)
      let key = Data(destination.absoluteString.utf8)
      guard !folders.contains(key), files.insert(key).inserted else {
        throw FolderBackupPreparationError.destinationConflict
      }
      candidates.append(
        Candidate(
          source: source, destination: destination, usesUndatedFolder: planned.usesUndatedFolder))
    }
    try Task.checkCancellation()
    return FolderBackupPreparation(
      profileID: profile.id, candidates: candidates, excludedEntries: inventory.excludedEntries,
      skippedSpecialEntries: inventory.skippedSpecialEntries, filteredFiles: filteredFiles,
      existingAtSetup: existingAtSetup)
  }

  private static func milliseconds(_ time: Date?) throws -> Int64? {
    guard let time else { return nil }
    let raw = (time.timeIntervalSince1970 * 1_000).rounded(.down)
    guard let converted = Int64(exactly: raw) else { throw BackupPlanningError.unsupportedDate }
    return converted
  }
}
