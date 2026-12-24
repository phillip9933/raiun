import Foundation
import RaiunCore

private enum ScheduledBackupSource {
  case folder(FolderBackupProfile, UUID)
  case camera(ScheduledPhotoBackupCheck, PhotoBackupSetup)
}

extension AppStore {
  /// The active, unlocked owner scene can perform due work for saved opt-ins.
  /// Check-only consent never reaches the upload hooks.
  func watchScheduledBackupChecks(
    context: AccountSearchContext, scene: AppLockSceneState.ID, epoch: UUID
  ) async {
    guard let permission = try? appLock.captureAdmission(),
      let account = try? folderBackupsAccount(context),
      let disk = try? FolderBackupProfileStore(library: FileLibraryDisk.root())
    else { return }
    let revision = backupCheckScheduleRevision
    let current: @MainActor @Sendable () -> Bool = {
      !Task.isCancelled && self.backupCheckScheduleRevision == revision
        && BackupCheckBackgroundRuntime.protectedDataAvailable
        && self.appLock.ownerSceneRevision(scene) == epoch && self.appLock.accepts(permission)
        && self.searchContextIsCurrent(context)
    }
    while current() {
      let saved: SavedFolderBackupProfiles
      let sources: [(UUID, ScheduledBackupSource)]
      do {
        saved = try disk.prepareBackupSchedule(for: account)
        sources = try scheduledBackupSources(saved, account: account, disk: disk)
      } catch {
        backupCheckSchedule.configureBackground(nil, due: nil)
        return
      }
      guard current() else { return }
      let eligible = backupCheckSchedule.next(saved.schedule)
      backupCheckSchedule.configureBackground(
        backgroundBackupSession(context), due: eligible?.backgroundDate)
      guard let next = eligible,
        let source = sources.first(where: { $0.0 == next.saved.consentID })?.1
      else { return }
      if ContinuousClock.now < next.deadline {
        let wake = backupCheckSchedule.foregroundWake(before: next.deadline)
        do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
        continue
      }
      guard current() else { return }
      guard !folderBackupRuns.running, backupCheckSchedule.claim(next) else {
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        continue
      }
      let admitted = await runScheduledBackup(
        source, due: next.saved, account: account, context: context, disk: disk,
        expiresIn: .seconds(120), current: current)
      if !admitted { return }
    }
  }

  private func scheduledBackupSources(
    _ saved: SavedFolderBackupProfiles, account: CloudAccount, disk: FolderBackupProfileStore
  ) throws -> [(UUID, ScheduledBackupSource)] {
    var sources = saved.profiles.compactMap { profile -> (UUID, ScheduledBackupSource)? in
      guard let id = profile.scheduledRunID, let revision = saved.revision else { return nil }
      return (id, .folder(profile, revision))
    }
    if let camera = saved.scheduledPhotoBackup {
      guard let id = camera.runID, !sources.contains(where: { $0.0 == id }),
        let setup = try disk.photoBackupSetup(
          for: account, space: camera.space, folder: camera.folder, itemID: camera.itemID)
      else { throw FolderBackupProfileError.invalidProfile }
      sources.append((id, .camera(camera, setup)))
    }
    return sources
  }

  /// Only an existing sign-in, explicitly admitted in the foreground, can run.
  /// A cold launch or enabled App Lock never grants access to the sources.
  func runScheduledBackgroundBackupCheck() async {
    let foregroundSession = backupCheckSchedule.takeBackgroundSession()
    guard let context = searchContext(), let foregroundSession,
      backgroundBackupSession(context) == foregroundSession,
      BackupCheckBackgroundRuntime.isBackgroundAndProtected,
      let account = try? folderBackupsAccount(context),
      let permission = try? appLock.captureAdmission(),
      let disk = try? FolderBackupProfileStore(library: FileLibraryDisk.root())
    else { return }

    let revision = backupCheckScheduleRevision
    let current: @MainActor @Sendable () -> Bool = {
      !Task.isCancelled && self.backupCheckScheduleRevision == revision
        && BackupCheckBackgroundRuntime.isBackgroundAndProtected
        && self.backgroundBackupSession(context) == foregroundSession
        && self.appLock.accepts(permission)
    }
    guard current(), let saved = try? disk.prepareBackupSchedule(for: account),
      let sources = try? scheduledBackupSources(saved, account: account, disk: disk),
      let next = backupCheckSchedule.next(saved.schedule)
    else { return }

    if !folderBackupRuns.running,
      let source = sources.first(where: { $0.0 == next.saved.consentID })?.1,
      backupCheckSchedule.claim(next)
    {
      let admitted = await runScheduledBackup(
        source, due: next.saved, account: account, context: context, disk: disk,
        expiresIn: .seconds(25), current: current)
      if !admitted { return }
    }
    if current(), let remaining = try? disk.read(for: account) {
      let eligible = backupCheckSchedule.next(remaining.schedule)
      backupCheckSchedule.configureBackground(
        foregroundSession, due: eligible?.rearmedBackgroundDate())
    }
  }

  private func backgroundBackupSession(_ context: AccountSearchContext)
    -> BackupCheckSchedule.BackgroundSession?
  {
    guard !Task.isCancelled, searchContextIsCurrent(context),
      appLock.confirmedSettings?.enabled == false,
      !appLock.settingsChangeInProgress
    else { return nil }
    return .init(accountGeneration: context.generation, appLockEpoch: appLock.presentationIdentity)
  }

  private func runScheduledBackup(
    _ source: ScheduledBackupSource, due: BackupScheduleDeadline, account: CloudAccount,
    context: AccountSearchContext, disk: FolderBackupProfileStore, expiresIn: Duration,
    current: @escaping @MainActor @Sendable () -> Bool
  ) async -> Bool {
    let id = due.consentID
    var status: BackupCheckSchedule.Status?
    defer { backupCheckSchedule.finish(id, status: status) }
    guard current() else { return false }
    do {
      // Persist a short interruption delay before reading any source or starting an upload.
      // Per-file receipts independently prevent replay of already submitted uploads.
      let claim = try disk.moveBackupDeadline(
        due, to: Date.now.addingTimeInterval(BackupScheduleDeadline.interruptionDelay), for: account
      )
      status = await checkScheduledBackup(
        source, id: id, account: account, context: context, disk: disk,
        expiresIn: expiresIn, current: current)
      if current(), status != nil {
        _ = try disk.moveBackupDeadline(
          claim, to: Date.now.addingTimeInterval(BackupScheduleDeadline.interval), for: account)
      }
      return true
    } catch {
      if current() { status = .checkFailed }
      backupCheckSchedule.configureBackground(nil, due: nil)
      return false
    }
  }

  private func checkScheduledBackup(
    _ source: ScheduledBackupSource, id: UUID, account: CloudAccount,
    context: AccountSearchContext, disk: FolderBackupProfileStore, expiresIn: Duration,
    current: @escaping @MainActor @Sendable () -> Bool
  ) async -> BackupCheckSchedule.Status? {
    let expires = ContinuousClock.now.advanced(by: expiresIn)
    let runCurrent: @MainActor @Sendable () -> Bool = {
      current() && ContinuousClock.now < expires
    }
    var uploading = false
    guard runCurrent() else { return nil }
    do {
      switch source {
      case .folder(let profile, let revision):
        guard spaces.contains(where: { FileVersionsContext.sameSpace($0, profile.space) }) else {
          throw FolderBackupProfileError.destinationNeedsConfirmation
        }
        let plan = try await network {
          guard await runCurrent() else { throw CancellationError() }
          return try FolderBackupPreparation.inspect(profile, account: account)
        }
        let saved = try disk.read(for: account)
        guard runCurrent(), saved.revision == revision,
          saved.profiles.contains(where: { $0.id == profile.id && $0.scheduledRunID == id })
        else { return nil }
        if plan.candidates.isEmpty {
          return .noCandidates
        } else if profile.automaticUploadID == id {
          guard !folderBackupRuns.running else { return nil }
          uploading = true
          backupCheckSchedule.markUploading(id)
          let count = try await runAutomaticFolderBackup(
            plan, profile: profile, revision: revision, context: context, current: runCurrent)
          guard runCurrent(), try disk.read(for: account).revision == revision else { return nil }
          return .automaticResult(count)
        } else {
          return .review
        }
      case .camera(let check, let setup):
        return try await checkScheduledCameraPage(
          check, setup: setup, id: id, account: account, context: context, disk: disk,
          current: runCurrent)
      }
    } catch is CancellationError {
      return nil
    } catch PhotoBackupReviewError.limit {
      return runCurrent() ? .cameraLimit : nil
    } catch let pending as AutomaticBackupNeedsReview {
      return runCurrent() ? pending.reason : nil
    } catch {
      return runCurrent() ? (uploading ? .automaticStopped : .checkFailed) : nil
    }
  }

  private func checkScheduledCameraPage(
    _ check: ScheduledPhotoBackupCheck, setup: PhotoBackupSetup, id: UUID,
    account: CloudAccount, context: AccountSearchContext, disk: FolderBackupProfileStore,
    current: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> BackupCheckSchedule.Status? {
    guard spaces.contains(where: { FileVersionsContext.sameSpace($0, check.space) }) else {
      throw FolderBackupProfileError.destinationNeedsConfirmation
    }
    let reader = PhotoBackupMetadataReader()
    let authorized: @MainActor @Sendable () -> Bool = {
      current() && reader.statusWithoutPrompt() == .full
    }
    let saved = try disk.read(for: account)
    guard saved.scheduledPhotoBackup == check else { return nil }
    let previous = saved.scheduledPhotoCursor
    let page = try await reader.reviewScheduledPage(
      setup, account: account, space: check.space, destination: check.folder,
      after: previous?.marker, current: current)
    guard authorized(), try disk.read(for: account).scheduledPhotoBackup == check else {
      return nil
    }
    let status: BackupCheckSchedule.Status
    var next = page.last
    if page.review.candidates.isEmpty {
      status = page.needsReview ? .review : .noCandidates
    } else if check.automaticUploadID == id {
      guard !folderBackupRuns.running else { return nil }
      backupCheckSchedule.markUploading(id)
      do {
        let count = try await runAutomaticCameraBackup(
          page.review, setup: setup, target: check, context: context, current: authorized)
        status = page.needsReview ? .review : .automaticResult(count)
      } catch is CancellationError {
        return nil
      } catch {
        guard authorized() else { return nil }
        // A source-specific failure must not pin every later asset behind it.
        // Step by one asset and leave the rest of the page reachable next time.
        // Confirmed or uncertain submissions are still protected by the journal.
        next = page.first
        status = (error as? AutomaticBackupNeedsReview)?.reason ?? .automaticStopped
      }
    } else {
      status = .review
    }
    guard authorized() else { return nil }
    if let next {
      try disk.advancePhotoBackupCursor(next, after: previous, target: check, for: account)
    }
    return status
  }

}
