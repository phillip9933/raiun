import Foundation
import RaiunCore
import Synchronization

final class PhotoBackupRunLease: Sendable {
  private let open = Mutex(true)
  var isOpen: Bool { open.withLock { $0 } }
  func revoke() { open.withLock { $0 = false } }
}

extension AppStore {
  func photoBackupSetup(
    for destination: OrdinaryFolderDestination, choice: ChosenScanDestination? = nil
  ) throws -> PhotoBackupSetup? {
    guard scanDestinationIsCurrent(destination, choice: choice) else {
      throw FolderBackupProfileError.changed
    }
    let account = try folderBackupsAccount(destination.session)
    return try FolderBackupProfileStore(library: FileLibraryDisk.root()).photoBackupSetup(
      for: account, space: destination.space, folder: destination.folder,
      itemID: destination.folderItemID)
  }

  func setPhotoBackupSetup(
    _ setup: PhotoBackupSetup?, for destination: OrdinaryFolderDestination,
    choice: ChosenScanDestination? = nil
  )
    throws
  {
    guard scanDestinationIsCurrent(destination, choice: choice), !folderBackupRuns.running else {
      throw FolderBackupProfileError.changed
    }
    let account = try folderBackupsAccount(destination.session)
    try FolderBackupProfileStore(library: FileLibraryDisk.root()).setPhotoBackupSetup(
      setup, for: account, space: destination.space, folder: destination.folder,
      itemID: destination.folderItemID)
    backupCheckScheduleRevision = UUID()
  }

  func photoBackupSchedule(
    for destination: OrdinaryFolderDestination, choice: ChosenScanDestination?
  ) throws -> ScheduledPhotoBackupCheck? {
    guard scanDestinationIsCurrent(destination, choice: choice) else {
      throw FolderBackupProfileError.changed
    }
    let saved = try folderBackupProfiles(session: destination.session).scheduledPhotoBackup
    guard let saved,
      FileVersionsContext.sameSpace(saved.space, destination.space),
      FileVersionsContext.sameURL(saved.folder, destination.folder),
      saved.itemID.utf8.elementsEqual(destination.folderItemID.utf8)
    else { return nil }
    return saved
  }

  func setPhotoBackupScheduledCheck(
    _ enabled: Bool, setup: PhotoBackupSetup,
    for destination: OrdinaryFolderDestination, choice: ChosenScanDestination?
  ) throws -> ScheduledPhotoBackupCheck? {
    guard scanDestinationIsCurrent(destination, choice: choice), !folderBackupRuns.running,
      !enabled || PhotoBackupMetadataReader().statusWithoutPrompt() == .full
    else { throw FolderBackupProfileError.changed }
    let account = try folderBackupsAccount(destination.session)
    try FolderBackupProfileStore(library: FileLibraryDisk.root()).setPhotoBackupScheduledCheck(
      enabled, for: account, setup: setup, space: destination.space,
      folder: destination.folder, itemID: destination.folderItemID)
    backupCheckScheduleRevision = UUID()
    return try photoBackupSchedule(for: destination, choice: choice)
  }

  func setPhotoBackupAutomaticUpload(
    _ enabled: Bool, setup: PhotoBackupSetup,
    for destination: OrdinaryFolderDestination, choice: ChosenScanDestination?
  ) throws -> ScheduledPhotoBackupCheck? {
    guard scanDestinationIsCurrent(destination, choice: choice),
      !enabled || PhotoBackupMetadataReader().statusWithoutPrompt() == .full
    else { throw FolderBackupProfileError.changed }
    let account = try folderBackupsAccount(destination.session)
    try FolderBackupProfileStore(library: FileLibraryDisk.root()).setPhotoBackupAutomaticUpload(
      enabled, for: account, setup: setup, space: destination.space,
      folder: destination.folder, itemID: destination.folderItemID)
    backupCheckScheduleRevision = UUID()
    return try photoBackupSchedule(for: destination, choice: choice)
  }

  func setPhotoBackupAutomaticFolderCreation(
    _ enabled: Bool, setup: PhotoBackupSetup,
    for destination: OrdinaryFolderDestination, choice: ChosenScanDestination?,
    expectedAutomaticUploadID: UUID
  ) throws -> ScheduledPhotoBackupCheck? {
    guard scanDestinationIsCurrent(destination, choice: choice),
      !enabled
        || (!folderBackupRuns.running && PhotoBackupMetadataReader().statusWithoutPrompt() == .full)
    else { throw FolderBackupProfileError.changed }
    let account = try folderBackupsAccount(destination.session)
    try FolderBackupProfileStore(library: FileLibraryDisk.root())
      .setPhotoBackupAutomaticFolderCreation(
        enabled, for: account, setup: setup, space: destination.space, folder: destination.folder,
        itemID: destination.folderItemID, expectedAutomaticUploadID: expectedAutomaticUploadID)
    backupCheckScheduleRevision = UUID()
    return try photoBackupSchedule(for: destination, choice: choice)
  }

  func startPhotoBackup(
    _ review: PhotoBackupReview, unmeteredOnly: Bool,
    destination: OrdinaryFolderDestination,
    choice: ChosenScanDestination? = nil, conflicts: BackupConflictDecision
  ) throws -> Task<FolderBackupSummary, Error> {
    let lease = PhotoBackupRunLease()
    try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
    return try folderBackupRuns.start(
      revoke: { lease.revoke() },
      {
        try await self.runPhotoBackup(
          review, unmeteredOnly: unmeteredOnly, destination: destination, choice: choice,
          lease: lease, conflicts: conflicts)
      })
  }

  private func runPhotoBackup(
    _ review: PhotoBackupReview, unmeteredOnly: Bool, destination: OrdinaryFolderDestination,
    choice: ChosenScanDestination?, lease: PhotoBackupRunLease, conflicts: BackupConflictDecision
  ) async throws -> FolderBackupSummary {
    try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
    let saved = destination.session.account
    let networkPolicy: HTTPNetworkPolicy = unmeteredOnly ? .unmeteredOnly : .standard
    let client = OpenCloudClient(
      account: try folderBackupsAccount(destination.session), networkPolicy: networkPolicy)
    let space = destination.space
    let base = destination.folder
    let authorization = try await credential(saved, refreshOAuth: !unmeteredOnly)
    try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
    let live = try await network {
      try await self.requirePhotoBackup(
        review, destination: destination, choice: choice, lease: lease)
      return try await client.listSpaces(credential: authorization)
    }
    try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
    guard live.contains(where: { FileVersionsContext.sameSpace($0, space) }) else {
      throw FolderBackupRunError.destinationChanged
    }
    let check = BackupFileCheck(
      mode: review.initialBackup, client: client, accountID: saved.id, space: space, base: base,
      baseID: destination.folderItemID, credential: authorization
    ) {
      try await self.requirePhotoBackup(
        review, destination: destination, choice: choice, lease: lease)
    }
    var summary = FolderBackupSummary()
    for candidate in review.candidates {
      try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
      let outcome = try await network {
        try await check.inspect(candidate.destination, library: self.library) { staging in
          try await PhotoBackupOriginalReader().stage(
            candidate, expectedAccess: review.access, accountID: saved.id, in: staging,
            maximumBytes: 8 * 1_024 * 1_024 * 1_024, current: { lease.isOpen })
        }
      }
      try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
      guard
        try await summary.shouldUpload(
          outcome, name: candidate.destination.lastPathComponent, conflicts: conflicts)
      else { continue }
      try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
      let parent = candidate.destination.deletingLastPathComponent()
      guard
        let id = library.uploadPhotoBackup(
          candidate, access: review.access, account: saved, space: space,
          networkPolicy: networkPolicy,
          current: { lease.isOpen },
          beforeSubmit: { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requirePhotoBackup(
              review, destination: destination, choice: choice, lease: lease)
          },
          credential: { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requirePhotoBackup(
              review, destination: destination, choice: choice, lease: lease)
            let access = try await self.credential(saved, refreshOAuth: !unmeteredOnly)
            try self.requirePhotoBackup(
              review, destination: destination, choice: choice, lease: lease)
            try await self.network {
              try await self.requirePhotoBackup(
                review, destination: destination, choice: choice, lease: lease)
              try await client.prepareBackupUploadFolder(
                parent, under: base, expectedBaseID: destination.folderItemID, in: space,
                credential: access)
            }
            try self.requirePhotoBackup(
              review, destination: destination, choice: choice, lease: lease)
            return access
          })
      else { throw FolderBackupRunError.fileStopped }
      let status = try await waitForBackupUpload(id, accountID: saved.id)
      try requirePhotoBackup(review, destination: destination, choice: choice, lease: lease)
      switch status {
      case .completed: summary.uploaded += 1
      case .alreadyPresent:
        _ = try await summary.shouldUpload(
          review.initialBackup == .missingOnly ? .occupied : .conflict,
          name: candidate.destination.lastPathComponent, conflicts: conflicts)
      default: throw FolderBackupRunError.fileStopped
      }
    }
    return summary
  }

  private func requirePhotoBackup(
    _ review: PhotoBackupReview, destination: OrdinaryFolderDestination,
    choice: ChosenScanDestination?, lease: PhotoBackupRunLease
  ) throws {
    try Task.checkCancellation()
    guard lease.isOpen, scanDestinationIsCurrent(destination, choice: choice),
      review.accountID.utf8.elementsEqual(destination.session.account.id.utf8),
      FileVersionsContext.sameURL(review.server, destination.session.account.server),
      FileVersionsContext.sameSpace(review.space, destination.space),
      FileVersionsContext.sameURL(review.destination, destination.folder),
      !review.candidates.isEmpty
    else { throw FolderBackupRunError.destinationChanged }
    try PhotoBackupOriginalReader.require(review.access, current: { lease.isOpen })
  }
}
