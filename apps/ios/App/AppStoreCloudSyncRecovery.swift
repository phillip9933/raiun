import Foundation
import RaiunCore

extension AppStore {
  func saveCloudSyncRecoveryCopy(
    name: String, baseline: FolderSyncDecision.Baseline, scope: SyncScope, revision: UUID,
    deadline: ContinuousClock.Instant, admission: ScanBatchAdmission
  ) async throws {
    try requireSync(scope)
    guard scope.background == nil else { throw FolderSyncPreview.Failure.manual }
    let pair = scope.pair
    let account = try folderBackupsAccount(scope.session)
    let disk = try syncDisk()
    let client = makeClient(scope.session.account)
    let authorization = try await credential(scope.session.account)
    let destination = try FolderSyncReview.cloudRecoveryName(for: name)
    let reservation = UUID()
    let requireCurrent: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
    }
    let recheckSource: @Sendable () throws -> Void = {
      try pair.source.syncVerify(
        name: name, expected: baseline.local, account: account, expectedLineage: pair.lineage,
        path: scope.path, requireCurrent: { try admission.require() })
    }
    let created = try await network {
      try await requireCurrent()
      let stage = try pair.source.syncStage(
        name: name, expected: baseline.local, account: account, expectedLineage: pair.lineage,
        path: scope.path,
        requireCurrent: {
          try admission.require()
          try FolderSyncPreview.requireTimeRemaining(until: deadline)
        })
      defer { try? stage.discard() }
      let created = try await client.folderSyncRecoveryCopy(
        original: name, destination: destination, stage: stage, baseline: baseline,
        space: pair.space, folder: pair.folder, folderID: pair.folderID, credential: authorization,
        path: scope.path, recheckSource: recheckSource,
        reserve: {
          try await self.reserveCloudSyncRecovery(
            name: name, baseline: baseline, destination: destination, scope: scope,
            revision: revision,
            deadline: deadline, admission: admission, reservation: reservation)
        }, requireCurrent: requireCurrent)
      try stage.discard()
      return created
    }
    try await requireCurrent()
    _ = try disk.confirmCloudRecoveryCopy(
      pair.id, name: name, baseline: baseline, destination: destination, created: created,
      for: account, reservation: reservation, path: scope.path)
  }

  private func reserveCloudSyncRecovery(
    name: String, baseline: FolderSyncDecision.Baseline, destination: String,
    scope: SyncScope, revision: UUID, deadline: ContinuousClock.Instant,
    admission: ScanBatchAdmission, reservation: UUID
  ) throws {
    try admission.require()
    try requireSync(scope)
    try FolderSyncPreview.requireTimeRemaining(until: deadline)
    let account = try folderBackupsAccount(scope.session)
    try syncDisk().reserveCloudRecoveryCopy(
      scope.pair.id, name: name, baseline: baseline, destination: destination, for: account,
      revision: revision, path: scope.path, reservation: reservation)
  }
}
