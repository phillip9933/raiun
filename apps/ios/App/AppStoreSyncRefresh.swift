import Foundation
import RaiunCore

/// An OS wake is never an authorization. Only the same signed-in process that
/// scheduled the pair can spend this permission, and only once per delivery.
struct SyncRefresh: Sendable {
  static let identifier = "app.raiun.ios.folder-sync"
  let accountGeneration: UUID
  let lockEpoch: UUID
  let schedule: UUID
  let scene: AppLockSceneState.ID
  let sceneEpoch: UUID
  let pairID: UUID
  let consent: UUID
  let due: ContinuousClock.Instant

  struct Window: Sendable {
    let request: SyncRefresh
    let expires: ContinuousClock.Instant

    func admits(_ pair: FolderSyncPair, now: ContinuousClock.Instant = .now) -> Bool {
      now >= request.due && now < expires && pair.id == request.pairID
        && pair.automaticDownloads == true && pair.backgroundConsent == request.consent
        && !pair.hasPendingDeviceFolder
    }
  }
}

extension AppStore {
  func invalidateSyncRefresh() {
    if folderBackupRuns.syncRefresh != nil {
      BackupCheckBackgroundRuntime.cancel(identifier: SyncRefresh.identifier)
      folderBackupRuns.syncRefresh = nil
    }
    if folderBackupRuns.syncRefreshUnavailable { folderBackupRuns.syncRefreshUnavailable = false }
  }

  private func syncRefreshSessionIsCurrent(
    _ request: SyncRefresh, context: AccountSearchContext
  ) -> Bool {
    !Task.isCancelled && searchContextIsCurrent(context)
      && context.generation == request.accountGeneration
      && automaticScheduleRevision == request.schedule
      && appLock.presentationIdentity == request.lockEpoch
      && appLock.confirmedSettings?.enabled == false && !appLock.settingsChangeInProgress
      && BackupCheckBackgroundRuntime.protectedDataAvailable
  }

  func scheduleSyncRefresh(
    _ pairs: [FolderSyncPair], context: AccountSearchContext, scene: AppLockSceneState.ID,
    epoch: UUID
  ) {
    guard appLock.ownerSceneRevision(scene) == epoch, searchContextIsCurrent(context),
      !Task.isCancelled
    else { return }
    armSyncRefresh(pairs, context: context, scene: scene, epoch: epoch)
  }

  private func armSyncRefresh(
    _ pairs: [FolderSyncPair], context: AccountSearchContext, scene: AppLockSceneState.ID,
    epoch: UUID
  ) {
    let next = pairs.compactMap { pair -> SyncRefresh? in
      guard pair.automaticDownloads == true, let consent = pair.backgroundConsent,
        !pair.hasPendingDeviceFolder
      else { return nil }
      return SyncRefresh(
        accountGeneration: context.generation, lockEpoch: appLock.presentationIdentity,
        schedule: automaticScheduleRevision, scene: scene, sceneEpoch: epoch, pairID: pair.id,
        consent: consent, due: folderBackupRuns.automaticDeadline(for: pair.id))
    }.min { $0.due < $1.due }
    guard let next else {
      invalidateSyncRefresh()
      return
    }
    guard syncRefreshSessionIsCurrent(next, context: context),
      BackupCheckBackgroundRuntime.canRefresh
    else {
      invalidateSyncRefresh()
      folderBackupRuns.syncRefreshUnavailable = true
      return
    }
    if let existing = folderBackupRuns.syncRefresh,
      existing.consent == next.consent, existing.pairID == next.pairID, existing.due == next.due,
      syncRefreshSessionIsCurrent(existing, context: context)
    {
      return
    }
    let seconds = ContinuousClock.now.duration(to: next.due).components.seconds
    do {
      try BackupCheckBackgroundRuntime.submit(
        due: Date.now.addingTimeInterval(Double(max(0, seconds))),
        identifier: SyncRefresh.identifier)
      folderBackupRuns.syncRefresh = next
      if folderBackupRuns.syncRefreshUnavailable { folderBackupRuns.syncRefreshUnavailable = false }
    } catch {
      invalidateSyncRefresh()
      folderBackupRuns.syncRefreshUnavailable = true
    }
  }

  func requireSyncRefresh(
    _ window: SyncRefresh.Window, context: AccountSearchContext, pair: FolderSyncPair
  ) throws {
    guard window.admits(pair), syncRefreshSessionIsCurrent(window.request, context: context),
      BackupCheckBackgroundRuntime.isBackgroundAndProtected
    else { throw CancellationError() }
  }

  func runSyncRefresh() async {
    guard let request = folderBackupRuns.syncRefresh else { return }
    folderBackupRuns.syncRefresh = nil
    guard let context = searchContext(), syncRefreshSessionIsCurrent(request, context: context),
      BackupCheckBackgroundRuntime.isBackgroundAndProtected,
      let saved = try? syncPairs(context)
    else { return }
    let window = SyncRefresh.Window(request: request, expires: .now.advanced(by: .seconds(25)))
    // Resubmit before the expensive work. Expiration can end this task at any await.
    let ready =
      !folderBackupRuns.running && !loading
      && saved.pairs.contains { window.admits($0) }
      && folderBackupRuns.automaticDeadline(for: request.pairID) == request.due
    if ready { folderBackupRuns.deferAutomaticRun(for: request.pairID) }
    armSyncRefresh(saved.pairs, context: context, scene: request.scene, epoch: request.sceneEpoch)
    guard ready else { return }
    do {
      try await runAutomaticDownloads(
        request.pairID, context: context, scene: request.scene, epoch: request.sceneEpoch,
        background: window)
    } catch {
      if syncRefreshSessionIsCurrent(request, context: context),
        !folderBackupRuns.waitingForPower.contains(request.pairID)
      {
        // Returning to the app can interrupt a read before any write is reserved.
        // Never clear an older warning or assume an unreadable journal is clean.
        if !BackupCheckBackgroundRuntime.isBackgroundAndProtected,
          let pair = try? syncPairs(context).pairs.first(where: { $0.id == request.pairID }),
          !pair.hasUnconfirmedOperation
        {
          return
        }
        folderBackupRuns.automaticResult(for: request.pairID, needsReview: true, complete: false)
      }
    }
  }
}
