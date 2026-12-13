import CryptoKit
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
  private func syncDisk() throws -> FolderBackupProfileStore {
    try FolderBackupProfileStore(library: FileLibraryDisk.root())
  }

  func syncPairs(_ context: AccountSearchContext) throws -> SavedSyncPairs {
    try syncDisk().syncPairs(for: folderBackupsAccount(context))
  }

  func forgetSyncPair(_ id: UUID, revision: UUID, context: AccountSearchContext) throws {
    guard !folderBackupRuns.running else { throw FolderBackupRunError.busy }
    try syncDisk().forgetSyncPair(id, for: folderBackupsAccount(context), revision: revision)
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

  private func checkSyncAgainstBackups(_ pair: FolderSyncPair, account: CloudAccount) async throws {
    let disk = try syncDisk()
    let snapshot = try disk.read(for: account)
    let enabled = snapshot.profiles.filter { !$0.paused }
    try await network {
      guard try pair.source.syncFolderLineage(account: account) == pair.lineage else {
        throw FolderSyncPreview.Failure.stale
      }
      for backup in enabled {
        try Task.checkCancellation()
        guard !pair.overlaps(space: backup.space, folder: backup.destination),
          try !FolderSyncPair.overlaps(
            pair.lineage, backup.source.syncFolderLineage(account: account))
        else { throw FolderSyncPreview.Failure.overlap }
      }
    }
    guard try disk.read(for: account).revision == snapshot.revision else {
      throw FolderSyncPreview.Failure.stale
    }
    try disk.requireFreeLocalFolder(pair.lineage, account: account, excluding: pair.id)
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
    _ id: UUID, session: AccountSearchContext, scene: AppLockSceneState.ID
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
      session: session, scene: scene, epoch: epoch, permission: permission, pair: pair)
    let preview = try await compare(scope, revision: revision)
    guard !folderBackupRuns.running else { throw FolderSyncPreview.Failure.stale }
    return FolderSyncReviewSession(
      context: session, scene: scene, sceneRevision: epoch, admission: permission,
      pair: pair, preview: preview)
  }

  private struct SyncScope: Sendable {
    let session: AccountSearchContext
    let scene: AppLockSceneState.ID
    let epoch: UUID
    let permission: AppLockController.Admission
    let pair: FolderSyncPair
  }

  private func requireSync(_ scope: SyncScope) throws {
    try Task.checkCancellation()
    try appLock.require(scope.permission)
    guard appLock.ownerSceneRevision(scope.scene) == scope.epoch,
      UIApplication.shared.applicationState == .active,
      UIApplication.shared.isProtectedDataAvailable,
      !loading, scanSpaceIsCurrent(scope.pair.space)
    else { throw CancellationError() }
    _ = try folderBackupsAccount(scope.session)
  }

  private func compare(_ scope: SyncScope, revision: UUID) async throws -> FolderSyncPreview {
    try requireSync(scope)
    let pair = scope.pair
    let account = try folderBackupsAccount(scope.session)
    try await checkSyncAgainstBackups(pair, account: account)
    try requireSync(scope)
    let client = makeClient(scope.session.account)
    let authorization = try await credential(scope.session.account)
    try requireSync(scope)
    let rows = try await network {
      let remote = try await client.folderSyncInventory(
        space: pair.space, folder: pair.folder, folderID: pair.folderID, credential: authorization,
        requireCurrent: { try await self.requireSync(scope) })
      try await self.requireSync(scope)
      let local = try pair.source.syncInventory(account: account, expectedLineage: pair.lineage)
      return try pair.compare(
        local: local, remote: remote, offerCloudRestore: client.supportsAtomicSyncCreation,
        offerLocalEdits: true)
    }
    try requireSync(scope)
    guard try syncPairs(scope.session).revision == revision else {
      throw FolderSyncPreview.Failure.stale
    }
    return FolderSyncPreview(pairID: pair.id, revision: revision, rows: rows)
  }

  func applyFolderSync(
    _ row: FolderSyncPreview.Row, review: FolderSyncReviewSession
  ) async throws {
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair)
    try requireSync(scope)
    let preview = review.preview
    let copy = try preview.consume(row, pairID: scope.pair.id, revision: preview.revision)
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let work = try folderBackupRuns.start(revoke: revoke, syncScene: scope.scene) {
      let fresh = try await self.compare(scope, revision: preview.revision)
      try self.requireSync(scope)
      try preview.confirm(row, against: fresh)
      _ = try await self.copySyncFile(
        row.name, copy: copy, scope: scope, revision: preview.revision, admission: admission)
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
  func applyNewSyncFiles(
    review: FolderSyncReviewSession, didVerify: @escaping @MainActor (Int) -> Void
  ) async throws {
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair)
    try requireSync(scope)
    let preview = review.preview
    let rows = try preview.consumeNewFiles(pairID: scope.pair.id, revision: preview.revision)
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let work = try folderBackupRuns.start(revoke: revoke, syncScene: scope.scene) {
      var revision = preview.revision
      for (index, row) in rows.enumerated() {
        try self.requireSync(scope)
        try admission.require()
        let snapshot = try self.syncPairs(scope.session)
        guard snapshot.revision == revision, ContinuousClock.now < preview.expires,
          let pair = snapshot.pairs.first(where: { $0.id == scope.pair.id })
        else { throw FolderSyncPreview.Failure.stale }
        let current = SyncScope(
          session: scope.session, scene: scope.scene, epoch: scope.epoch,
          permission: scope.permission, pair: pair)
        let fresh = try await self.compare(current, revision: revision)
        try self.requireSync(current)
        let copy = try fresh.consumeNextNewFile(
          rows[index...], pairID: pair.id, revision: revision, deadline: preview.expires)
        revision = try await self.copySyncFile(
          row.name, copy: copy, scope: current, revision: revision, admission: admission)
        didVerify(index + 1)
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

  private func copySyncFile(
    _ name: String, copy: FolderSyncPreview.Copy, scope: SyncScope, revision: UUID,
    admission: ScanBatchAdmission
  ) async throws -> UUID {
    let account = try folderBackupsAccount(scope.session)
    let pair = scope.pair
    let client = makeClient(scope.session.account)
    let authorization = try await credential(scope.session.account)
    let check: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
    }
    try await check()
    let disk = try syncDisk()
    var expected = revision
    let verified: FolderSyncDecision.Baseline
    switch copy {
    case .upload(let local), .restoreCloud(let local, _), .uploadEdit(let local, _):
      if case .restoreCloud = copy, !client.supportsAtomicSyncCreation {
        throw FolderSyncPreview.Failure.stale
      }
      let remote = try await network {
        let bytes = try pair.source.syncRead(
          name: name, expected: local, account: account, expectedLineage: pair.lineage,
          requireCurrent: { try admission.require() }
        )
        try await check()
        if case .uploadEdit(_, let previous) = copy {
          return try await client.folderSyncUploadEdit(
            name: name, bytes: bytes, previous: previous, space: pair.space, folder: pair.folder,
            folderID: pair.folderID, credential: authorization, requireCurrent: check)
        }
        return try await client.folderSyncUpload(
          name: name, bytes: bytes, space: pair.space, folder: pair.folder, folderID: pair.folderID,
          credential: authorization, requireCurrent: check)
      }
      if case .uploadEdit(_, let previous) = copy {
        try await check()
        return try disk.recordLocalEdit(
          pair.id, name: name, previous: previous,
          verified: .init(local: local, remote: remote), for: account, revision: revision)
      }
      if case .restoreCloud(_, let previous) = copy {
        try await check()
        return try disk.recordCloudRestore(
          pair.id, name: name, previous: .init(local: local, remote: previous), created: remote,
          for: account, revision: revision)
      }
      verified = .init(local: local, remote: remote)
    case .saveServerCopy(let conflict):
      let published = try await network {
        let bytes = try await client.folderSyncDownload(
          name: name, expected: conflict.remote, space: pair.space, folder: pair.folder,
          folderID: pair.folderID, credential: authorization, requireCurrent: check)
        try await check()
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard let fingerprint = FolderSyncDecision.Local(sha256: digest),
          conflict.previousDownload.map({ $0 == fingerprint }) ?? true
        else { throw FolderSyncPreview.Failure.stale }
        try pair.source.syncCreate(
          name: conflict.destinationName, bytes: bytes, account: account,
          expectedLineage: pair.lineage, preserving: (name, conflict.local),
          requireCurrent: { try admission.require() })
        return fingerprint
      }
      try await check()
      // A sibling is not a common baseline for the two originals.
      return try disk.recordServerCopy(
        pair.id, name: name, verified: .init(local: published, remote: conflict.remote),
        for: account, revision: revision)
    case .download(let remote), .restoreDevice(let remote, _):
      let bytes = try await network {
        try await client.folderSyncDownload(
          name: name, expected: remote, space: pair.space, folder: pair.folder,
          folderID: pair.folderID,
          credential: authorization, requireCurrent: check)
      }
      try await check()
      // A restore keeps the verified baseline throughout, even on cancellation.
      if case .download = copy {
        expected = try disk.recordSync(
          pair.id, name: name, verified: nil, for: account, revision: revision)
      }
      let local = try await network {
        try await check()
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard let fingerprint = FolderSyncDecision.Local(sha256: digest) else {
          throw FolderSyncPreview.Failure.stale
        }
        if case .restoreDevice(_, let saved) = copy, fingerprint != saved {
          throw FolderSyncPreview.Failure.stale
        }
        try pair.source.syncCreate(
          name: name, bytes: bytes, account: account, expectedLineage: pair.lineage,
          requireCurrent: { try admission.require() })
        return fingerprint
      }
      verified = .init(local: local, remote: remote)
    }
    try await check()
    return try disk.recordSync(
      pair.id, name: name, verified: verified, for: account, revision: expected)
  }
}
