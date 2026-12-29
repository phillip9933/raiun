import Foundation
import RaiunCore
import UIKit

/// Carries no credentials. A review stays bound to the specific presentation
/// that obtained both inventories, including the scene's active revision.
@MainActor
struct FolderSyncReviewSession {
  let context: AccountSearchContext
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  let pair: FolderSyncPair
  let preview: FolderSyncPreview
}

extension AppStore {
  func syncDisk() throws -> FolderBackupProfileStore {
    try FolderBackupProfileStore(library: FileLibraryDisk.root())
  }

  func syncPairs(_ context: AccountSearchContext) throws -> SavedSyncPairs {
    try syncDisk().syncPairs(for: folderBackupsAccount(context))
  }

  func forgetSyncPair(_ id: UUID, revision: UUID, context: AccountSearchContext) throws {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    try syncDisk().forgetSyncPair(id, for: folderBackupsAccount(context), revision: revision)
    folderBackupRuns.resetAutomaticSchedule(for: id)
    invalidateSyncRefresh()
    automaticScheduleRevision = UUID()
  }

  func checkBackupAgainstSync(_ profile: FolderBackupProfile, account: CloudAccount) async throws {
    let disk = try syncDisk()
    let pairs = try disk.syncPairs(for: account).pairs
    guard !pairs.contains(where: { $0.overlaps(space: profile.space, folder: profile.destination) })
    else { throw FolderSyncPreview.Failure.overlap }
    guard try disk.hasSyncReservations(account: account) else { return }
    let lineage = try await network { try profile.source.syncFolderLineage(account: account) }
    try disk.requireFreeLocalFolder(lineage, account: account)
    guard
      !(try disk.syncPairs(for: account)).pairs.contains(where: {
        $0.overlaps(space: profile.space, folder: profile.destination)
      })
    else { throw FolderSyncPreview.Failure.overlap }
  }

  func checkSyncAgainstBackups(
    _ pair: FolderSyncPair, account: CloudAccount, path: FolderSyncPath = .init(),
    additionalIdentity: Data? = nil
  ) async throws {
    let disk = try syncDisk()
    let snapshot = try disk.read(for: account)
    let enabled = snapshot.profiles.filter { !$0.paused }
    try await network {
      guard try pair.source.syncFolderLineage(account: account) == pair.lineage else {
        throw FolderSyncPreview.Failure.stale
      }
      for backup in enabled {
        try Task.checkCancellation()
        let backupLineage = try backup.source.syncFolderLineage(account: account)
        guard !pair.overlaps(space: backup.space, folder: backup.destination),
          !FolderSyncPair.overlaps(pair.lineage, backupLineage),
          !path.steps.contains(where: { $0.localID == backupLineage.first }),
          additionalIdentity == nil || additionalIdentity != backupLineage.first
        else { throw FolderSyncPreview.Failure.overlap }
      }
    }
    guard try disk.read(for: account).revision == snapshot.revision else {
      throw FolderSyncPreview.Failure.stale
    }
    try disk.requireFreeLocalFolder(
      pair.lineage, account: account, excluding: pair.id, path: path,
      additionalIdentity: additionalIdentity)
  }

  func saveSyncPair(
    source: FolderBackupSource, name: String, choice: ChosenScanDestination
  ) async throws -> UUID {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    let target = choice.target
    guard folderBackupDestinationScopeIsCurrent(choice.scope),
      scanDestinationIsCurrent(target, choice: choice)
    else { throw CancellationError() }
    let account = try folderBackupsAccount(target.session)
    _ = try await scanDestinationCredential(for: choice, client: makeClient(target.session.account))
    guard scanDestinationIsCurrent(target, choice: choice) else { throw CancellationError() }
    let lineage = try await network { try source.syncFolderLineage(account: account) }
    let pair = FolderSyncPair(
      name: name, source: source, space: target.space, folder: target.folder,
      folderID: target.folderItemID, lineage: lineage)
    try await checkSyncAgainstBackups(pair, account: account)
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    guard folderBackupDestinationScopeIsCurrent(choice.scope),
      scanDestinationIsCurrent(target, choice: choice)
    else { throw CancellationError() }
    try syncDisk().addSyncPair(pair, for: account)
    return pair.id
  }

  func compareFolderSync(
    _ id: UUID, session: AccountSearchContext, scene: AppLockSceneState.ID,
    path: FolderSyncPath = .init()
  ) async throws -> FolderSyncReviewSession {
    guard !folderBackupRuns.running, let epoch = appLock.ownerSceneRevision(scene) else {
      throw FolderSyncPreview.Failure.stale
    }
    let permission = try appLock.captureAdmission()
    let snapshot = try syncPairs(session)
    guard let pair = snapshot.pairs.first(where: { $0.id == id }),
      let revision = snapshot.revision
    else { throw FolderSyncPreview.Failure.stale }
    let scope = SyncScope(
      session: session, scene: scene, epoch: epoch, permission: permission, pair: pair, path: path)
    let preview = try await compare(scope, revision: revision)
    guard !folderBackupRuns.running else { throw FolderSyncPreview.Failure.stale }
    return FolderSyncReviewSession(
      context: session, scene: scene, sceneRevision: epoch, admission: permission,
      pair: pair, preview: preview)
  }

  func compareSyncChild(_ name: String, from review: FolderSyncReviewSession, grouped: Bool = false)
    async throws
    -> FolderSyncReviewSession
  {
    let preview = review.preview
    let pair = review.pair
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: pair, path: preview.path)
    try requireSync(scope)
    guard !folderBackupRuns.running, preview.pairID == pair.id,
      preview.path.steps.count < 64, ContinuousClock.now < preview.expires,
      try syncPairs(review.context).revision == preview.revision,
      preview.rows.contains(where: {
        $0.name.utf8.elementsEqual(name.utf8) && $0.value == .matchingFolder
      })
    else { throw FolderSyncPreview.Failure.stale }
    let account = try folderBackupsAccount(review.context)
    let client = makeClient(review.context.account)
    let credential = try await credential(review.context.account)
    try requireSync(scope)
    let path = try await network {
      let local = try pair.source.syncChildIdentity(
        name: name, account: account, expectedLineage: pair.lineage, path: scope.path)
      try await self.requireSync(scope)
      let remote = try await client.folderSyncChildID(
        name: name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
        credential: credential, path: scope.path,
        requireCurrent: { try await self.requireSync(scope) })
      return try scope.path.appending(name: name, localID: local, remoteID: remote)
    }
    try requireSync(scope)
    guard ContinuousClock.now < preview.expires, !folderBackupRuns.running,
      try syncPairs(review.context).revision == preview.revision
    else { throw FolderSyncPreview.Failure.stale }
    if grouped {
      let child = SyncScope(
        session: review.context, scene: review.scene,
        epoch: review.sceneRevision, permission: review.admission, pair: pair, path: path)
      let fresh = try await compare(child, revision: preview.revision, grouped: true)
      return FolderSyncReviewSession(
        context: review.context, scene: review.scene,
        sceneRevision: review.sceneRevision, admission: review.admission, pair: pair, preview: fresh
      )
    }
    return try await compareFolderSync(
      pair.id, session: review.context, scene: review.scene, path: path)
  }

  func compareMatchingSubfolders(from review: FolderSyncReviewSession) async throws
    -> FolderSyncPreview.SubfolderReview
  {
    let pair = review.pair
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: pair, path: review.preview.path)
    try requireSync(scope)
    let result = try await review.preview.reviewMatchingSubfolders(
      localRoots: pair.lineage, remoteRoots: [pair.space.rootItemID, pair.folderID]
    ) { parent, name in
      try self.requireSync(scope)
      let bound = FolderSyncReviewSession(
        context: review.context, scene: review.scene, sceneRevision: review.sceneRevision,
        admission: review.admission, pair: pair, preview: parent)
      let child = try await self.compareSyncChild(name, from: bound, grouped: true)
      try self.requireSync(scope)
      return child.preview
    }
    try requireSync(scope)
    guard !folderBackupRuns.running,
      try syncPairs(review.context).revision == review.preview.revision
    else { throw FolderSyncPreview.Failure.stale }
    return result
  }

  struct SyncScope: Sendable {
    let session: AccountSearchContext
    let scene: AppLockSceneState.ID
    let epoch: UUID
    let permission: AppLockController.Admission
    let pair: FolderSyncPair
    let path: FolderSyncPath
    var background: SyncRefresh.Window? = nil
  }

  func requireSync(_ scope: SyncScope) throws {
    try Task.checkCancellation()
    try appLock.require(scope.permission)
    try folderBackupRuns.requireAutomaticPower(for: scope.pair.id)
    if let window = scope.background {
      try requireSyncRefresh(window, context: scope.session, pair: scope.pair)
    } else {
      guard appLock.ownerSceneRevision(scope.scene) == scope.epoch,
        UIApplication.shared.applicationState == .active
      else { throw CancellationError() }
    }
    guard UIApplication.shared.isProtectedDataAvailable,
      !loading, scanSpaceIsCurrent(scope.pair.space)
    else { throw CancellationError() }
    _ = try folderBackupsAccount(scope.session)
  }

  func compare(
    _ scope: SyncScope, revision: UUID, automatic: Bool = false, grouped: Bool = false
  ) async throws
    -> FolderSyncPreview
  {
    try requireSync(scope)
    let pair = scope.pair
    let account = try folderBackupsAccount(scope.session)
    try await checkSyncAgainstBackups(pair, account: account, path: scope.path)
    try requireSync(scope)
    let client =
      automatic
      ? OpenCloudClient(account: account, networkPolicy: .unmeteredUnconstrained)
      : makeClient(scope.session.account)
    let authorization = try await credential(scope.session.account, refreshOAuth: !automatic)
    try requireSync(scope)
    let rows = try await network {
      let remote = try await client.folderSyncInventory(
        space: pair.space, folder: pair.folder, folderID: pair.folderID, credential: authorization,
        path: scope.path,
        requireCurrent: { try await self.requireSync(scope) })
      try await self.requireSync(scope)
      let local = try pair.source.syncInventory(
        account: account, expectedLineage: pair.lineage, path: scope.path,
        observeFileIdentity: !automatic || pair.syncsEdits)
      return try pair.compare(
        local: local, remote: remote, offerCloudRestore: client.supportsAtomicSyncCreation,
        // Pending writes require a separate manual decision. A group may never retry one.
        offerLocalEdits: true, path: scope.path, automatic: automatic || grouped,
        offerCloudRecovery: !automatic && !grouped)
    }
    try requireSync(scope)
    guard try syncPairs(scope.session).revision == revision else {
      throw FolderSyncPreview.Failure.stale
    }
    return FolderSyncPreview(
      pairID: pair.id, revision: revision, rows: rows, path: scope.path,
      pendingNames: automatic ? [] : try pair.pendingFileNames(in: scope.path),
      verifiedOriginals: automatic ? [:] : try pair.verifiedOriginals(in: scope.path))
  }

  func applyFolderSync(
    _ row: FolderSyncPreview.Row, review: FolderSyncReviewSession
  ) async throws {
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair, path: review.preview.path)
    try requireSync(scope)
    let preview = review.preview
    let copy = try preview.consume(row, pairID: scope.pair.id, revision: preview.revision)
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let work = try folderBackupRuns.start(revoke: revoke, syncScene: scope.scene) {
      let fresh = try await self.compare(scope, revision: preview.revision)
      try self.requireSync(scope)
      try preview.confirm(row, against: fresh)
      if case .saveCloudRecoveryCopy(let baseline) = copy {
        try await self.saveCloudSyncRecoveryCopy(
          name: row.name, baseline: baseline, scope: scope, revision: preview.revision,
          deadline: preview.expires, admission: admission)
      } else {
        _ = try await self.copySyncFile(
          row.name, copy: copy, scope: scope, revision: preview.revision, admission: admission,
          deadline: preview.expires)
      }
      return FolderBackupSummary()
    }
    _ = try await withTaskCancellationHandler {
      try await work.value
    } onCancel: {
      admission.revoke()
      work.cancel()
    }
  }

  /// Only the original selection is eligible. Each verified write issues the
  /// sole revision that may authorize the next file, even after a download
  /// temporarily recorded an incomplete receipt.
  func applySelectedSyncChanges(
    review: FolderSyncReviewSession, batch: FolderSyncPreview.NewFileBatch,
    selected: Set<FolderSyncPreview.NewFileChoice.ID>,
    didBegin: @escaping @MainActor () -> Void = {},
    didVerify: @escaping @MainActor (Int) -> Void
  ) async throws {
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair, path: review.preview.path)
    try requireSync(scope)
    let preview = review.preview
    let groups = try preview.consumeSelectedNewFiles(
      batch, selected: selected, pairID: scope.pair.id, revision: preview.revision)
    let deadline = batch.expires
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let work = try folderBackupRuns.start(revoke: revoke, syncScene: scope.scene) {
      var revision = preview.revision
      var verified = 0
      // Refuse the whole selection before the first write if another reviewed
      // folder already changed. The preflight never replaces per-file checks.
      for group in groups {
        let current = SyncScope(
          session: scope.session, scene: scope.scene, epoch: scope.epoch,
          permission: scope.permission, pair: scope.pair, path: group.path)
        try admission.require()
        guard ContinuousClock.now < deadline else { throw FolderSyncPreview.Failure.stale }
        let fresh = try await self.compare(current, revision: revision, grouped: true)
        try self.requireSync(current)
        _ = try fresh.consumeNextNewFile(
          group.rows[...], pairID: scope.pair.id, revision: revision, deadline: deadline,
          path: group.path, requireIdentity: true)
      }
      for group in groups {
        for (index, row) in group.rows.enumerated() {
          try self.requireSync(scope)
          try admission.require()
          let snapshot = try self.syncPairs(scope.session)
          guard snapshot.revision == revision, ContinuousClock.now < deadline,
            let pair = snapshot.pairs.first(where: { $0.id == scope.pair.id }),
            !pair.hasPendingDeviceFolder
          else { throw FolderSyncPreview.Failure.stale }
          let current = SyncScope(
            session: scope.session, scene: scope.scene, epoch: scope.epoch,
            permission: scope.permission, pair: pair, path: group.path)
          let fresh = try await self.compare(current, revision: revision, grouped: true)
          try self.requireSync(current)
          let copy = try fresh.consumeNextNewFile(
            group.rows[index...], pairID: pair.id, revision: revision, deadline: deadline,
            path: group.path, requireIdentity: true)
          didBegin()
          revision = try await self.copySyncFile(
            row.name, copy: copy, scope: current, revision: revision, admission: admission,
            deadline: deadline, grouped: true)
          verified += 1
          didVerify(verified)
        }
      }
      return FolderBackupSummary()
    }
    try await withTaskCancellationHandler {
      _ = try await work.value
    } onCancel: {
      admission.revoke()
      work.cancel()
    }
  }

  /// Read both versions without publishing a file. Repeat the ordinary-folder
  /// inventory and hashes before committing the matching receipts together.
  func verifySyncMatches(review: FolderSyncReviewSession, page: Int = 0) async throws -> Int {
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair, path: review.preview.path)
    try requireSync(scope)
    let preview = review.preview
    let revision = preview.revision
    let pair = scope.pair
    guard !pair.hasPendingDeviceFolder else { throw FolderSyncPreview.Failure.stale }
    let rows = try preview.consumeMatchCandidates(pairID: pair.id, revision: revision, page: page)
    let deadline = preview.expires
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let check: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
      guard ContinuousClock.now < deadline else { throw FolderSyncPreview.Failure.stale }
    }
    let work = try folderBackupRuns.start(revoke: revoke, syncScene: scope.scene) {
      let before = try await self.compare(scope, revision: revision)
      try before.requireMatchesCurrent(
        rows, pairID: pair.id, revision: revision, deadline: preview.expires, path: preview.path,
        page: page)
      let account = try self.folderBackupsAccount(scope.session)
      let client = self.makeClient(scope.session.account)
      let authorization = try await self.credential(scope.session.account)
      let candidates = try rows.map { row in
        guard let candidate = row.match else { throw FolderSyncPreview.Failure.manual }
        return FolderSyncReview.Entry(name: row.name, value: candidate)
      }
      let matches = try await self.network {
        try await client.folderSyncMatchStages(
          candidates, space: pair.space, folder: pair.folder, folderID: pair.folderID,
          credential: authorization, path: scope.path, requireCurrent: check
        ) { name, local in
          try pair.source.syncVerify(
            name: name, expected: local, account: account, expectedLineage: pair.lineage,
            path: scope.path, requireCurrent: { try admission.require() })
        }
      }
      let after = try await self.compare(scope, revision: revision)
      try after.requireMatchesCurrent(
        rows, pairID: pair.id, revision: revision, deadline: preview.expires, path: preview.path,
        page: page)
      try await check()
      if !matches.isEmpty {
        _ = try self.syncDisk().recordSyncMatches(
          pair.id, matches: matches, for: account, revision: revision, path: scope.path)
      }
      return FolderBackupSummary(alreadyPresent: matches.count)
    }
    return try await withTaskCancellationHandler {
      try await work.value.alreadyPresent
    } onCancel: {
      admission.revoke()
      work.cancel()
    }
  }

  private func copySyncFile(
    _ name: String, copy: FolderSyncPreview.Copy, scope: SyncScope, revision: UUID,
    admission: ScanBatchAdmission, deadline: ContinuousClock.Instant, automatic: Bool = false,
    grouped: Bool = false
  ) async throws -> UUID {
    let account = try folderBackupsAccount(scope.session)
    let pair = scope.pair
    guard !pair.hasPendingDeviceFolder else { throw FolderSyncPreview.Failure.stale }
    let client =
      automatic
      ? OpenCloudClient(account: account, networkPolicy: .unmeteredUnconstrained)
      : makeClient(scope.session.account)
    let authorization = try await credential(scope.session.account, refreshOAuth: !automatic)
    let check: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
    }
    // Expiration prevents new writes. Submitted writes still need readback
    // and recovery under the same account, scene and lock admission.
    let beforeWrite: @Sendable () throws -> Void = {
      try admission.require()
      try FolderSyncPreview.requireTimeRemaining(until: deadline)
    }
    try await check()
    try beforeWrite()
    let disk = try syncDisk()
    var expected = revision
    if automatic {
      guard pair.automaticDownloads == true,
        scope.path.steps.isEmpty || pair.includesMatchingSubfolders
      else {
        throw FolderSyncPreview.Failure.stale
      }
      switch copy {
      case .download: break
      case .saveServerCopy(let serverCopy):
        guard pair.syncsEdits, serverCopy.previousDownload == nil else {
          throw FolderSyncPreview.Failure.manual
        }
      case .uploadEdit(let local, let previous):
        guard pair.syncsEdits, (local.size ?? 0) > 0 else {
          throw FolderSyncPreview.Failure.manual
        }
        expected = try disk.beginAutomaticEdit(
          pair.id, name: name, previous: previous, for: account, revision: revision,
          path: scope.path)
      default: throw FolderSyncPreview.Failure.manual
      }
    } else if case .uploadEdit = copy {
      expected = try disk.beginReviewedEdit(
        pair.id, name: name, copy: copy, grouped: grouped, for: account,
        revision: revision, path: scope.path)
    }
    let verified: FolderSyncDecision.Baseline
    switch copy {
    case .saveCloudRecoveryCopy:
      throw FolderSyncPreview.Failure.manual
    case .upload(let local), .restoreCloud(let local, _), .uploadEdit(let local, _):
      if case .restoreCloud = copy, !client.supportsAtomicSyncCreation {
        throw FolderSyncPreview.Failure.stale
      }
      let remote = try await network {
        let stage = try pair.source.syncStage(
          name: name, expected: local, account: account, expectedLineage: pair.lineage,
          path: scope.path, requireCurrent: beforeWrite)
        defer { try? stage.discard() }
        let recheck: @Sendable () throws -> Void = {
          try pair.source.syncVerify(
            name: name, expected: local, account: account, expectedLineage: pair.lineage,
            path: scope.path, requireCurrent: { try admission.require() })
        }
        let verifySource: @Sendable () throws -> Void = {
          try beforeWrite()
          try recheck()
          try beforeWrite()
        }
        try await check()
        let result: FolderSyncDecision.Remote
        if case .uploadEdit(_, let previous) = copy {
          result = try await client.folderSyncUploadEdit(
            name: name, stage: stage, previous: previous, space: pair.space, folder: pair.folder,
            folderID: pair.folderID, credential: authorization, path: scope.path,
            deadline: deadline, recheckSource: verifySource, requireCurrent: check)
          try await check()
          try recheck()
        } else {
          result = try await client.folderSyncUpload(
            name: name, stage: stage, space: pair.space, folder: pair.folder,
            folderID: pair.folderID,
            credential: authorization, path: scope.path, deadline: deadline,
            recheckSource: verifySource,
            requireCurrent: check)
        }
        try stage.discard()
        return result
      }
      if case .uploadEdit(_, let previous) = copy {
        try await check()
        return try disk.recordLocalEdit(
          pair.id, name: name, previous: previous,
          verified: .init(local: local, remote: remote), for: account, revision: expected,
          path: scope.path)
      }
      if case .restoreCloud(_, let previous) = copy {
        try await check()
        return try disk.recordCloudRestore(
          pair.id, name: name, previous: .init(local: local, remote: previous), created: remote,
          for: account, revision: revision, path: scope.path)
      }
      verified = .init(local: local, remote: remote)
    case .saveServerCopy(let conflict):
      let stage = try await network {
        try await client.folderSyncDownloadStage(
          name: name, expected: conflict.remote, space: pair.space, folder: pair.folder,
          folderID: pair.folderID, credential: authorization, path: scope.path,
          requireCurrent: check)
      }
      defer { try? stage.discard() }
      try await check()
      try beforeWrite()
      if automatic {
        expected = try disk.beginAutomaticServerCopy(
          pair.id, name: name, copy: conflict, for: account, revision: revision, path: scope.path)
      } else if grouped {
        expected = try disk.beginReviewedEdit(
          pair.id, name: name, copy: copy, grouped: true, for: account,
          revision: revision, path: scope.path)
      }
      let published = try await network {
        try await check()
        let fingerprint = try stage.fingerprint()
        guard conflict.previousDownload.map({ $0 == fingerprint }) ?? true
        else { throw FolderSyncPreview.Failure.stale }
        try pair.source.syncCreate(
          name: conflict.destinationName, stage: stage, account: account,
          expectedLineage: pair.lineage, preserving: (name, conflict.local), path: scope.path,
          deadline: deadline, requireCurrent: { try admission.require() })
        try stage.discard()
        return fingerprint
      }
      try await check()
      // A sibling is not a common baseline for the two originals.
      return try disk.recordServerCopy(
        pair.id, name: name, verified: .init(local: published, remote: conflict.remote),
        for: account, revision: expected, path: scope.path)
    case .download(let remote), .restoreDevice(let remote, _):
      let stage = try await network {
        try await client.folderSyncDownloadStage(
          name: name, expected: remote, space: pair.space, folder: pair.folder,
          folderID: pair.folderID,
          credential: authorization, path: scope.path, requireCurrent: check)
      }
      defer { try? stage.discard() }
      try await check()
      try beforeWrite()
      // A restore keeps the verified baseline throughout, even on cancellation.
      if case .download = copy {
        expected = try disk.recordSync(
          pair.id, name: name, verified: nil, for: account, revision: revision, path: scope.path)
      }
      let local = try await network {
        try await check()
        let fingerprint = try stage.fingerprint()
        if case .restoreDevice(_, let saved) = copy, fingerprint != saved {
          throw FolderSyncPreview.Failure.stale
        }
        try pair.source.syncCreate(
          name: name, stage: stage, account: account, expectedLineage: pair.lineage,
          path: scope.path,
          deadline: deadline, requireCurrent: { try admission.require() })
        try stage.discard()
        return fingerprint
      }
      verified = .init(local: local, remote: remote)
    }
    try await check()
    return try disk.recordSync(
      pair.id, name: name, verified: verified, for: account, revision: expected, path: scope.path)
  }
}

extension AppStore {
  func enableAutomaticDownloads(
    review: FolderSyncReviewSession, requiresCharging: Bool = false,
    syncEdits: Bool = false, includeMatchingSubfolders: Bool = false,
    createDeviceFolders: Bool = false, allowBackground: Bool = false
  )
    async throws -> FolderSyncPair
  {
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair, path: review.preview.path)
    try requireSync(scope)
    let id = review.pair.id
    let revision = review.preview.revision
    guard !folderBackupRuns.running, review.pair.automaticDownloads != true else {
      throw FolderSyncPreview.Failure.stale
    }
    try review.preview.consumeAutomaticConsent(pairID: id, revision: revision)
    // Check both grants again before saving consent. No transfer or immediate run.
    _ = try await compare(scope, revision: revision, automatic: true)
    try requireSync(scope)
    guard !folderBackupRuns.running, ContinuousClock.now < review.preview.expires else {
      throw FolderSyncPreview.Failure.stale
    }
    return try changeAutomaticDownloads(
      true, id: id, revision: revision, context: review.context, requiresCharging: requiresCharging,
      syncEdits: syncEdits, includeMatchingSubfolders: includeMatchingSubfolders,
      createDeviceFolders: createDeviceFolders, allowBackground: allowBackground)
  }

  func disableAutomaticDownloads(_ id: UUID, context: AccountSearchContext) throws -> FolderSyncPair
  {
    let snapshot = try syncPairs(context)
    guard let revision = snapshot.revision,
      snapshot.pairs.contains(where: { $0.id == id && $0.automaticDownloads == true })
    else { throw FolderSyncPreview.Failure.stale }
    if folderBackupRuns.automaticPairID == id { folderBackupRuns.cancel() }
    return try changeAutomaticDownloads(false, id: id, revision: revision, context: context)
  }

  private func changeAutomaticDownloads(
    _ enabled: Bool, id: UUID, revision: UUID, context: AccountSearchContext,
    requiresCharging: Bool = false, syncEdits: Bool = false,
    includeMatchingSubfolders: Bool = false, createDeviceFolders: Bool = false,
    allowBackground: Bool = false
  ) throws -> FolderSyncPair {
    _ = try syncDisk().setAutomaticDownloads(
      enabled, pairID: id,
      for: folderBackupsAccount(context), revision: revision, requiresCharging: requiresCharging,
      syncEdits: syncEdits, includeMatchingSubfolders: includeMatchingSubfolders,
      createDeviceFolders: createDeviceFolders, allowBackground: allowBackground)
    folderBackupRuns.resetAutomaticSchedule(for: id)
    invalidateSyncRefresh()
    automaticScheduleRevision = UUID()
    guard let pair = try syncPairs(context).pairs.first(where: { $0.id == id }) else {
      throw FolderSyncPreview.Failure.stale
    }
    return pair
  }

  /// The active scene owns this task. A foreground transition may resume the
  /// clock, but only the current account can claim a due, opted-in pair.
  func watchAutomaticDownloads(
    context: AccountSearchContext, scene: AppLockSceneState.ID, epoch: UUID
  ) async {
    let schedule = automaticScheduleRevision
    while !Task.isCancelled, schedule == automaticScheduleRevision,
      appLock.ownerSceneRevision(scene) == epoch, searchContextIsCurrent(context)
    {
      guard let saved = try? syncPairs(context) else {
        invalidateSyncRefresh()
        return
      }
      scheduleSyncRefresh(saved.pairs, context: context, scene: scene, epoch: epoch)
      guard
        let next = saved.pairs.filter({
          $0.automaticDownloads == true && !$0.hasPendingDeviceFolder
        }).map({
          ($0.id, folderBackupRuns.automaticDeadline(for: $0.id))
        }).min(by: { $0.1 < $1.1 })
      else { return }
      if ContinuousClock.now < next.1 {
        do { try await Task.sleep(until: next.1, clock: .continuous) } catch { return }
        continue
      }
      if folderBackupRuns.running {
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        continue
      }
      folderBackupRuns.deferAutomaticRun(for: next.0)
      scheduleSyncRefresh(saved.pairs, context: context, scene: scene, epoch: epoch)
      do {
        try await runAutomaticDownloads(next.0, context: context, scene: scene, epoch: epoch)
      } catch {
        if schedule == automaticScheduleRevision, searchContextIsCurrent(context),
          !folderBackupRuns.waitingForPower.contains(next.0)
        {
          folderBackupRuns.automaticResult(for: next.0, needsReview: true, complete: false)
        }
      }
    }
  }

  private func automaticScope(
    _ id: UUID, context: AccountSearchContext,
    scene: AppLockSceneState.ID, epoch: UUID, permission: AppLockController.Admission,
    revision: UUID, path: FolderSyncPath = .init(), background: SyncRefresh.Window? = nil
  ) throws -> SyncScope {
    let snapshot = try syncPairs(context)
    guard snapshot.revision == revision,
      let pair = snapshot.pairs.first(where: { $0.id == id && $0.automaticDownloads == true }),
      !pair.hasPendingDeviceFolder, path.steps.isEmpty || pair.includesMatchingSubfolders
    else { throw FolderSyncPreview.Failure.stale }
    let scope = SyncScope(
      session: context, scene: scene, epoch: epoch,
      permission: permission, pair: pair, path: path, background: background)
    try requireSync(scope)
    return scope
  }

  private func automaticFolderTree(
    _ scope: SyncScope, root: FolderSyncPreview, admission: ScanBatchAdmission
  ) async throws -> [FolderSyncPreview] {
    let pair = scope.pair
    guard pair.includesMatchingSubfolders else { return [root] }
    let account = try folderBackupsAccount(scope.session)
    let client = OpenCloudClient(account: account, networkPolicy: .unmeteredUnconstrained)
    let authorization = try await credential(scope.session.account, refreshOAuth: false)
    let check: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
    }
    return try await root.matchingFolderTree(
      localRoots: pair.lineage, remoteRoots: [pair.space.rootItemID, pair.folderID]
    ) { parent, name in
      try await check()
      let parentPath = parent.path
      let path = try await self.network {
        let local = try pair.source.syncChildIdentity(
          name: name, account: account, expectedLineage: pair.lineage, path: parentPath)
        try await check()
        let remote = try await client.folderSyncChildID(
          name: name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
          credential: authorization, path: parentPath, requireCurrent: check)
        return try parentPath.appending(name: name, localID: local, remoteID: remote)
      }
      try await check()
      let child = SyncScope(
        session: scope.session, scene: scope.scene, epoch: scope.epoch,
        permission: scope.permission, pair: pair, path: path, background: scope.background)
      return try await self.compare(child, revision: root.revision, automatic: true)
    }
  }

  /// Remote IDs are absent from folder decision rows. Resolve the full set
  /// before mkdir so aliases cannot be hidden outside the current action batch.
  private func createAutomaticDeviceFolders(
    _ candidates: [FolderSyncAutomaticPlan.Action], in tree: [FolderSyncPreview],
    scope: SyncScope, admission: ScanBatchAdmission
  ) async throws {
    guard !candidates.isEmpty else { return }
    let pair = scope.pair
    guard pair.createsDeviceFolders, let root = tree.first else {
      throw FolderSyncPreview.Failure.stale
    }
    let deadline = min(root.expires, scope.background?.expires ?? root.expires)
    let account = try folderBackupsAccount(scope.session)
    let client = OpenCloudClient(account: account, networkPolicy: .unmeteredUnconstrained)
    let credential = try await self.credential(scope.session.account, refreshOAuth: false)
    let check: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
      guard ContinuousClock.now < deadline else { throw FolderSyncPreview.Failure.stale }
    }
    var seen = Set(tree.flatMap { $0.path.steps.map { Data($0.remoteID.utf8) } })
    var resolved: [(FolderSyncAutomaticPlan.Action, Data)] = []
    for action in candidates {
      try await check()
      guard let parent = tree.first(where: { $0.path == action.path }) else {
        throw FolderSyncPreview.Failure.stale
      }
      let id = try await client.folderSyncChildID(
        name: action.row.name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
        credential: credential, path: action.path, requireCurrent: check)
      let identity = Data(id.utf8)
      guard seen.insert(identity).inserted else { throw FolderSyncPreview.Failure.overlap }
      let proposal = try parent.proposal(for: action.row, source: .cloud(identity))
      try pair.requireNewFolder(proposal, in: action.path)
      resolved.append((action, identity))
    }

    var revision = root.revision
    for (action, identity) in resolved.prefix(FolderSyncAutomaticPlan.maximumActions) {
      try await check()
      let current = try automaticScope(
        pair.id, context: scope.session, scene: scope.scene, epoch: scope.epoch,
        permission: scope.permission, revision: revision, path: action.path,
        background: scope.background)
      // Each successful folder changes the pair revision. Never reuse its previous authority.
      let preview = try await compare(current, revision: revision, automatic: true)
      let proposal = try preview.proposal(for: action.row, source: .cloud(identity))
      revision = try await createSyncFolder(
        proposal, preview: preview, scope: current, admission: admission,
        deadline: deadline, automatic: true)
    }
  }

  func runAutomaticDownloads(
    _ id: UUID, context: AccountSearchContext,
    scene: AppLockSceneState.ID, epoch: UUID, observedAt: ContinuousClock.Instant? = nil,
    background: SyncRefresh.Window? = nil
  ) async throws {
    let permission = try appLock.captureAdmission()
    guard let initial = try syncPairs(context).revision else {
      throw FolderSyncPreview.Failure.stale
    }
    let scope = try automaticScope(
      id, context: context, scene: scene,
      epoch: epoch, permission: permission, revision: initial, background: background)
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let work = try folderBackupRuns.start(
      revoke: revoke, syncScene: background == nil ? scene : nil, automaticPairID: id,
      power: scope.pair.requiresCharging ? AutomaticDownloadPower() : nil
    ) {
      let samples = self.folderBackupRuns.takeEditSamples(for: id)
      let preview = try await self.compare(scope, revision: initial, automatic: true)
      let tree = try await self.automaticFolderTree(scope, root: preview, admission: admission)
      let plan = try FolderSyncAutomaticPlan(
        tree: tree, pair: scope.pair, previous: samples, now: observedAt ?? .now)
      try await self.createAutomaticDeviceFolders(
        plan.deviceFolders, in: tree, scope: scope, admission: admission)
      let expires = min(preview.expires, background?.expires ?? preview.expires)
      var revision = initial
      for (index, action) in plan.actions.enumerated() {
        try admission.require()
        guard ContinuousClock.now < expires else { throw FolderSyncPreview.Failure.stale }
        let current = try self.automaticScope(
          id, context: context, scene: scene,
          epoch: epoch, permission: permission, revision: revision, path: action.path,
          background: background)
        let fresh = try await self.compare(current, revision: revision, automatic: true)
        try self.requireSync(current)
        guard ContinuousClock.now < expires else { throw FolderSyncPreview.Failure.stale }
        let copy = try plan.consume(at: index, from: fresh, pair: current.pair, revision: revision)
        revision = try await self.copySyncFile(
          action.row.name, copy: copy, scope: current,
          revision: revision, admission: admission, deadline: expires, automatic: true)
      }
      try admission.require()
      try self.requireSync(scope)
      self.folderBackupRuns.finishAutomaticPass(for: id, plan: plan)
      return FolderBackupSummary()
    }
    let cutoff = background.map { window in
      Task {
        do { try await Task.sleep(until: window.expires, clock: .continuous) } catch { return }
        admission.revoke()
        work.cancel()
      }
    }
    defer { cutoff?.cancel() }
    try await withTaskCancellationHandler {
      _ = try await work.value
    } onCancel: {
      admission.revoke()
      work.cancel()
    }
  }
}
