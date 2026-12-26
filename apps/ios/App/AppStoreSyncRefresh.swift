import Foundation
import RaiunCore

/// An OS wake is never an authorization. Only the same signed-in process that
/// scheduled the pair can spend this permission, and only once per delivery.
struct SyncRefresh: Sendable {
  static let identifier = "app.raiun.ios.folder-sync"
  static let timeBudget: Duration = .seconds(25)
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
      now >= request.due && isOpen(at: now) && pair.id == request.pairID
        && pair.automaticDownloads == true && pair.backgroundConsent == request.consent
        && !pair.hasPendingDeviceFolder
    }

    func isOpen(at now: ContinuousClock.Instant = .now) -> Bool { now < expires }
  }

  func backgroundDate(now: ContinuousClock.Instant = .now, wallTime: Date = .now) -> Date {
    let remaining = now.duration(to: due).components
    let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
    return wallTime.addingTimeInterval(max(0, seconds))
  }

  fileprivate func matchesPairDeadline(_ other: SyncRefresh) -> Bool {
    pairID == other.pairID && consent == other.consent && due == other.due
  }
}

extension AppStore {
  func invalidateSyncRefresh(unavailable: Bool = false) {
    if folderBackupRuns.syncRefresh != nil {
      BackupCheckBackgroundRuntime.cancel(identifier: SyncRefresh.identifier)
      folderBackupRuns.syncRefresh = nil
    }
    if folderBackupRuns.syncRefreshUnavailable != unavailable {
      folderBackupRuns.syncRefreshUnavailable = unavailable
    }
  }

  private func syncRefreshSessionIsCurrent(
    _ request: SyncRefresh, context: AccountSearchContext
  ) -> Bool {
    searchContextIsCurrent(context)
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
    guard !Task.isCancelled else { return }
    let now = ContinuousClock.now
    let candidates = pairs.compactMap { pair -> SyncRefresh? in
      guard pair.automaticDownloads == true, let consent = pair.backgroundConsent,
        !pair.hasPendingDeviceFolder
      else { return nil }
      return SyncRefresh(
        accountGeneration: context.generation, lockEpoch: appLock.presentationIdentity,
        schedule: automaticScheduleRevision, scene: scene, sceneEpoch: epoch, pairID: pair.id,
        consent: consent, due: folderBackupRuns.automaticDeadline(for: pair.id, now: now))
    }
    guard let next = candidates.min(by: { $0.due < $1.due }) else {
      invalidateSyncRefresh()
      return
    }
    guard syncRefreshSessionIsCurrent(next, context: context),
      BackupCheckBackgroundRuntime.canRefresh
    else {
      invalidateSyncRefresh(unavailable: true)
      return
    }
    let existing = folderBackupRuns.syncRefresh
    if let existing, existing.matchesPairDeadline(next),
      syncRefreshSessionIsCurrent(existing, context: context)
    {
      return
    }
    do {
      try BackupCheckBackgroundRuntime.submit(
        due: next.backgroundDate(), identifier: SyncRefresh.identifier)
      folderBackupRuns.syncRefresh = next
      if folderBackupRuns.syncRefreshUnavailable { folderBackupRuns.syncRefreshUnavailable = false }
    } catch {
      // A failed replacement must not cancel a wake that can still claim its original pair.
      if let existing, BackupCheckBackgroundRuntime.canRefresh,
        syncRefreshSessionIsCurrent(existing, context: context),
        candidates.contains(where: existing.matchesPairDeadline)
      {
        folderBackupRuns.syncRefreshUnavailable = true
      } else {
        invalidateSyncRefresh(unavailable: true)
      }
    }
  }

  func requireSyncRefresh(
    _ window: SyncRefresh.Window, context: AccountSearchContext, pair: FolderSyncPair
  ) throws {
    try Task.checkCancellation()
    guard window.admits(pair), syncRefreshSessionIsCurrent(window.request, context: context),
      BackupCheckBackgroundRuntime.isBackgroundAndProtected
    else { throw CancellationError() }
  }

  func runSyncRefresh() async {
    let expires = ContinuousClock.now.advanced(by: SyncRefresh.timeBudget)
    guard let request = folderBackupRuns.syncRefresh else { return }
    folderBackupRuns.syncRefresh = nil
    guard !Task.isCancelled, BackupCheckBackgroundRuntime.isBackgroundAndProtected,
      let account = selectedAccount
    else { return }
    // A browser listing can block work without retiring the sign-in. Preserve its next wake.
    let context = AccountSearchContext(account: account, generation: contextGeneration)
    guard syncRefreshSessionIsCurrent(request, context: context) else { return }
    guard let saved = currentSyncRefreshPairs(context) else { return }
    let window = SyncRefresh.Window(request: request, expires: expires)
    let now = ContinuousClock.now
    let ready =
      !loading && saved.contains { window.admits($0, now: now) }
      && folderBackupRuns.claimBackgroundSync(request, now: now)
    // Submit the next wake before starting any potentially suspendable work.
    armSyncRefresh(saved, context: context, scene: request.scene, epoch: request.sceneEpoch)
    guard ready else { return }
    do {
      try await runAutomaticDownloads(
        request.pairID, context: context, scene: request.scene, epoch: request.sceneEpoch,
        background: window)
    } catch {
      reportSyncRefreshFailure(window, context: context)
    }
    // A run may have left an uncertain folder creation, which is ineligible for another wake.
    guard !Task.isCancelled, window.isOpen(), BackupCheckBackgroundRuntime.isBackgroundAndProtected,
      syncRefreshSessionIsCurrent(request, context: context),
      let remaining = currentSyncRefreshPairs(context)
    else { return }
    armSyncRefresh(remaining, context: context, scene: request.scene, epoch: request.sceneEpoch)
  }

  private func currentSyncRefreshPairs(_ context: AccountSearchContext) -> [FolderSyncPair]? {
    do {
      return try syncPairs(context).pairs
    } catch {
      guard !Task.isCancelled else { return nil }
      invalidateSyncRefresh(unavailable: true)
      return nil
    }
  }

  private func reportSyncRefreshFailure(_ window: SyncRefresh.Window, context: AccountSearchContext)
  {
    let request = window.request
    // System cancellation ends this task's access. Any write reservation is already on disk.
    guard !Task.isCancelled, syncRefreshSessionIsCurrent(request, context: context) else { return }
    if !window.isOpen() || !BackupCheckBackgroundRuntime.isBackgroundAndProtected
      || folderBackupRuns.waitingForPower.contains(request.pairID)
    {
      // Interrupted reads need no review. Keep existing warnings and any unconfirmed operation.
      if let pair = try? syncPairs(context).pairs.first(where: { $0.id == request.pairID }),
        !pair.hasUnconfirmedOperation
      {
        return
      }
    }
    folderBackupRuns.automaticResult(for: request.pairID, needsReview: true, complete: false)
  }
}
