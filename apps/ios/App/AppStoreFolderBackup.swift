import Foundation
import RaiunCore

extension AppStore {
  func folderBackupsAccount(_ session: AccountSearchContext) throws -> CloudAccount {
    try Task.checkCancellation()
    let saved = session.account
    guard !isUITest, searchContextIsCurrent(session),
      selectedAccount?.id.utf8.elementsEqual(saved.id.utf8) == true,
      selectedAccount.map({ FileVersionsContext.sameURL($0.server, saved.server) }) == true
    else { throw FolderBackupProfileError.changed }
    return CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
  }

  func folderBackupProfiles(session: AccountSearchContext) throws -> SavedFolderBackupProfiles {
    let account = try folderBackupsAccount(session)
    return try FolderBackupProfileStore(library: FileLibraryDisk.root()).read(for: account)
  }

  func setFolderBackupScheduledCheck(
    _ enabled: Bool, profileID: UUID, session: AccountSearchContext, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root())
      .setFolderBackupScheduledCheck(
        enabled, profileID: profileID, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func setFolderBackupAutomaticUpload(
    _ enabled: Bool, profileID: UUID, session: AccountSearchContext, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root())
      .setFolderBackupAutomaticUpload(
        enabled, profileID: profileID, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func setFolderBackupAutomaticFolderCreation(
    _ enabled: Bool, profileID: UUID, session: AccountSearchContext, expectedRevision: UUID,
    expectedAutomaticUploadID: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !enabled || !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root())
      .setFolderBackupAutomaticFolderCreation(
        enabled, profileID: profileID, for: account, expectedRevision: expectedRevision,
        expectedAutomaticUploadID: expectedAutomaticUploadID)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func updateFolderBackupProfiles(
    _ profiles: [FolderBackupProfile], session: AccountSearchContext, expectedRevision: UUID?
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root()).write(
      profiles, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func updateFolderBackupExclusions(
    _ exclusions: String, profileID: UUID, session: AccountSearchContext, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root()).updateExclusions(
      exclusions, profileID: profileID, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func updateFolderBackupMediaType(
    _ mediaType: FolderBackupMediaType, profileID: UUID, session: AccountSearchContext,
    expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root()).updateMediaType(
      mediaType, profileID: profileID, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func updateFolderBackupDateOrganization(
    _ dateOrganization: String, profileID: UUID, session: AccountSearchContext,
    expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root())
      .updateDateOrganization(
        dateOrganization, profileID: profileID, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func setFolderBackupReviewRequired(
    _ required: Bool, profileID: UUID, session: AccountSearchContext, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root()).setReviewRequired(
      required, profileID: profileID, for: account, expectedRevision: expectedRevision)
    if snapshot.revision != expectedRevision { backupCheckScheduleRevision = UUID() }
    return snapshot
  }

  func updateFolderBackupUnmeteredOnly(
    _ value: Bool, profileID: UUID, session: AccountSearchContext, expectedRevision: UUID
  ) throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let account = try folderBackupsAccount(session)
    let snapshot = try FolderBackupProfileStore(library: FileLibraryDisk.root())
      .updateUnmeteredOnly(
        value, profileID: profileID, for: account, expectedRevision: expectedRevision)
    backupCheckScheduleRevision = UUID()
    return snapshot
  }

  func saveFolderBackup(
    _ source: FolderBackupSource, name: String, exclusions: String,
    dateOrganization: String, timeZoneIdentifier: String, destination: OrdinaryFolderDestination,
    mediaType: FolderBackupMediaType = .allFiles, initialBackup: InitialBackup = .allFiles,
    startPaused: Bool = false, unmeteredOnly: Bool = false,
    choice: ChosenScanDestination? = nil
  ) async throws {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    if let choice, choice.scope.origin?.id != destination.id {
      throw FolderBackupProfileError.changed
    }
    try await saveVerifiedFolderBackup(
      source, name: name, exclusions: exclusions, dateOrganization: dateOrganization,
      timeZoneIdentifier: timeZoneIdentifier, target: choice?.target ?? destination,
      choice: choice, mediaType: mediaType, initialBackup: initialBackup, startPaused: startPaused,
      unmeteredOnly: unmeteredOnly)
  }

  func saveFolderBackup(
    _ source: FolderBackupSource, name: String, exclusions: String,
    dateOrganization: String, timeZoneIdentifier: String, settingsScope: ScanDestinationScope,
    choice: ChosenScanDestination, mediaType: FolderBackupMediaType = .allFiles,
    initialBackup: InitialBackup = .allFiles, startPaused: Bool = false,
    unmeteredOnly: Bool = false
  ) async throws {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    guard choice.scope.id == settingsScope.id,
      choice.target.session.id == settingsScope.session.id,
      folderBackupDestinationScopeIsCurrent(settingsScope)
    else { throw FolderBackupProfileError.changed }
    try await saveVerifiedFolderBackup(
      source, name: name, exclusions: exclusions, dateOrganization: dateOrganization,
      timeZoneIdentifier: timeZoneIdentifier, target: choice.target, choice: choice,
      mediaType: mediaType, initialBackup: initialBackup, startPaused: startPaused,
      unmeteredOnly: unmeteredOnly)
  }

  private func saveVerifiedFolderBackup(
    _ source: FolderBackupSource, name: String, exclusions: String,
    dateOrganization: String, timeZoneIdentifier: String, target: OrdinaryFolderDestination,
    choice: ChosenScanDestination?, mediaType: FolderBackupMediaType, initialBackup: InitialBackup,
    startPaused: Bool, unmeteredOnly: Bool
  ) async throws {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    try requireBackupDestination(target, choice: choice)
    let saved = target.session.account
    let account = CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
    let profiles = FolderBackupProfileStore(library: try FileLibraryDisk.root())
    let snapshot = try profiles.read(for: account)
    _ = try BackupExclusions(patterns: exclusions)
    let client = makeClient(saved)
    let (folder, space, itemID) = (target.folder, target.space, target.folderItemID)
    if let choice {
      _ = try await scanDestinationCredential(for: choice, client: client)
    } else {
      let authorization = try await credential(saved)
      try requireBackupDestination(target)
      try await network {
        try await client.checkOrdinaryUploadFolder(
          folder, expectedID: itemID, in: space, credential: authorization)
      }
    }
    try requireBackupDestination(target, choice: choice)
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let draft = FolderBackupProfile(
      name: name, source: source, space: space, destination: folder,
      destinationItemID: itemID, exclusions: exclusions,
      dateOrganization: dateOrganization, timeZoneIdentifier: timeZoneIdentifier,
      paused: startPaused, mediaType: mediaType, unmeteredOnly: unmeteredOnly)
    let profile = try await network {
      try draft.preparingInitialBackup(initialBackup, account: account)
    }
    try requireBackupDestination(target, choice: choice)
    try await checkBackupAgainstSync(profile, account: account)
    try requireBackupDestination(target, choice: choice)
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    try profiles.write(
      snapshot.profiles + [profile], for: account, expectedRevision: snapshot.revision)
    backupCheckScheduleRevision = UUID()
  }

  func backupConfirmationDestination(for profile: FolderBackupProfile) -> OrdinaryFolderDestination?
  {
    guard let destination = folderDestination(), folderDestinationIsCurrent(destination),
      FileVersionsContext.sameSpace(destination.space, profile.space),
      FileVersionsContext.sameURL(destination.folder, profile.destination),
      profile.destinationItemID?.utf8.elementsEqual(destination.folderItemID.utf8) != true
    else { return nil }
    return destination
  }

  func confirmFolderBackupDestination(
    _ profileID: UUID, destination: OrdinaryFolderDestination, expectedRevision: UUID
  ) async throws -> SavedFolderBackupProfiles {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    try requireBackupDestination(destination)
    let snapshot = try folderBackupProfiles(session: destination.session)
    guard snapshot.revision == expectedRevision,
      let profile = snapshot.profiles.first(where: { $0.id == profileID }),
      FileVersionsContext.sameSpace(destination.space, profile.space),
      FileVersionsContext.sameURL(destination.folder, profile.destination)
    else { throw FolderBackupProfileError.changed }
    let saved = destination.session.account
    let access = try await credential(saved)
    try requireBackupDestination(destination)
    let client = makeClient(saved)
    let (folder, space, itemID) = (destination.folder, destination.space, destination.folderItemID)
    try await network {
      try await client.checkOrdinaryUploadFolder(
        folder, expectedID: itemID, in: space, credential: access)
    }
    try requireBackupDestination(destination)
    return try updateFolderBackupProfiles(
      snapshot.profiles.map {
        $0.id == profileID ? $0.confirmingDestination(itemID: itemID) : $0
      }, session: destination.session, expectedRevision: expectedRevision)
  }

  func startFolderBackup(
    _ preparation: FolderBackupPreparation, session: AccountSearchContext, revision: UUID,
    conflicts: BackupConflictDecision
  ) throws -> Task<FolderBackupSummary, Error> {
    let profile = try currentBackupProfile(
      preparation.profileID, session: session, revision: revision)
    guard profile.destinationItemID != nil else {
      throw FolderBackupProfileError.destinationNeedsConfirmation
    }
    guard profile.needsReview else { throw FolderBackupProfileError.changed }
    let health = FolderBackupHealth(
      profileID: profile.id, accountID: session.account.id,
      reviewedCount: preparation.candidates.count)
    return try folderBackupRuns.start(folderHealth: health) {
      try await self.runFolderBackup(
        preparation, session: session, revision: revision, conflicts: conflicts)
    }
  }

  private func runFolderBackup(
    _ preparation: FolderBackupPreparation, session: AccountSearchContext, revision: UUID,
    conflicts: BackupConflictDecision
  ) async throws -> FolderBackupSummary {
    let profile = try currentBackupProfile(
      preparation.profileID, session: session, revision: revision)
    guard let destinationItemID = profile.destinationItemID else {
      throw FolderBackupProfileError.destinationNeedsConfirmation
    }
    let saved = session.account
    try await checkBackupAgainstSync(profile, account: folderBackupsAccount(session))
    _ = try currentBackupProfile(profile.id, session: session, revision: revision)
    let networkPolicy: HTTPNetworkPolicy = profile.unmeteredOnly ? .unmeteredOnly : .standard
    let client = OpenCloudClient(
      account: try folderBackupsAccount(session), networkPolicy: networkPolicy)
    let authorization = try await credential(saved, refreshOAuth: !profile.unmeteredOnly)
    _ = try currentBackupProfile(profile.id, session: session, revision: revision)
    let freshSpaces = try await network { try await client.listSpaces(credential: authorization) }
    guard freshSpaces.contains(where: { FileVersionsContext.sameSpace($0, profile.space) }) else {
      throw FolderBackupRunError.destinationChanged
    }
    _ = try currentBackupProfile(profile.id, session: session, revision: revision)
    try await network {
      try await client.checkOrdinaryUploadFolder(
        profile.destination, expectedID: destinationItemID, in: profile.space,
        credential: authorization)
    }
    let account = try folderBackupsAccount(session)
    let check = BackupFileCheck(
      mode: profile.initialBackup, client: client, accountID: saved.id, space: profile.space,
      base: profile.destination, baseID: destinationItemID, credential: authorization
    ) {
      // The revision is checked on both sides of each read-only comparison.
      // Keep the per-chunk admission check independent of the on-disk inventory.
      try await self.requireBackupSession(session, space: profile.space)
    }
    var summary = FolderBackupSummary()
    for candidate in preparation.candidates {
      let currentProfile = try currentBackupProfile(
        profile.id, session: session, revision: revision)
      guard currentProfile.mediaType.includes(contentType: candidate.source.contentType) else {
        throw FolderBackupProfileError.changed
      }
      let outcome = try await network {
        try await check.inspect(candidate.destination, library: self.library) { staging in
          try await staging.importBackupFile(
            candidate.source, from: profile.source, account: account)
        }
      }
      _ = try currentBackupProfile(profile.id, session: session, revision: revision)
      guard
        try await summary.shouldUpload(
          outcome, name: candidate.destination.lastPathComponent, conflicts: conflicts)
      else {
        folderBackupRuns.skippedFolderFile()
        continue
      }
      _ = try currentBackupProfile(profile.id, session: session, revision: revision)
      let parent = candidate.destination.deletingLastPathComponent()
      guard
        let id = library.uploadBackup(
          candidate.source, from: profile.source, account: saved,
          destination: candidate.destination,
          space: profile.space, networkPolicy: networkPolicy,
          credential: { [weak self] in
            guard let self else { throw CancellationError() }
            _ = try self.currentBackupProfile(profile.id, session: session, revision: revision)
            let access = try await self.credential(saved, refreshOAuth: !profile.unmeteredOnly)
            _ = try self.currentBackupProfile(profile.id, session: session, revision: revision)
            try await self.network {
              try await client.prepareBackupUploadFolder(
                parent, under: profile.destination, expectedBaseID: destinationItemID,
                in: profile.space, credential: access)
            }
            _ = try self.currentBackupProfile(profile.id, session: session, revision: revision)
            return access
          })
      else { throw FolderBackupRunError.fileStopped }
      folderBackupRuns.beginFolderFile(transferID: id)
      let status = try await waitForBackupUpload(id, accountID: saved.id)
      _ = try currentBackupProfile(profile.id, session: session, revision: revision)
      switch status {
      case .completed: summary.uploaded += 1
      case .alreadyPresent:
        _ = try await summary.shouldUpload(
          profile.initialBackup == .missingOnly ? .occupied : .conflict,
          name: candidate.destination.lastPathComponent, conflicts: conflicts)
      default: throw FolderBackupRunError.fileStopped
      }
      folderBackupRuns.finishFolderFile(transferID: id)
    }
    return summary
  }

  func waitForBackupUpload(_ id: String, accountID: String) async throws -> TransferEntry.Status {
    let activeLibrary = library
    await withTaskCancellationHandler {
      await activeLibrary.waitForAccountTask(id)
    } onCancel: {
      Task { @MainActor in activeLibrary.cancel(id) }
    }
    try Task.checkCancellation()
    guard !library.pendingLocalRecoveryAccounts.contains(accountID),
      let entry = library.transfers.first(where: { $0.id == id && $0.accountID == accountID })
    else { throw FolderBackupRunError.fileStopped }
    return entry.status
  }

  private func requireBackupSession(_ session: AccountSearchContext, space: CloudSpace) throws {
    _ = try folderBackupsAccount(session)
    guard !loading, spaces.contains(where: { FileVersionsContext.sameSpace($0, space) })
    else { throw FolderBackupProfileError.changed }
  }

  private func currentBackupProfile(
    _ id: UUID, session: AccountSearchContext, revision: UUID
  ) throws -> FolderBackupProfile {
    let snapshot = try folderBackupProfiles(session: session)
    guard !loading, snapshot.revision == revision,
      let profile = snapshot.profiles.first(where: { $0.id == id }), !profile.paused,
      spaces.contains(where: { FileVersionsContext.sameSpace($0, profile.space) })
    else { throw FolderBackupProfileError.changed }
    return profile
  }

  private func requireBackupDestination(
    _ destination: OrdinaryFolderDestination, choice: ChosenScanDestination? = nil
  ) throws {
    try Task.checkCancellation()
    guard scanDestinationIsCurrent(destination, choice: choice) else {
      throw FolderBackupProfileError.changed
    }
  }
}
