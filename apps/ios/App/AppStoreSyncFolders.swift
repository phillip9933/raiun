import Foundation
import RaiunCore

extension AppStore {
  func reviewMissingFolders(from review: FolderSyncReviewSession) async throws
    -> [FolderSyncPreview.FolderProposal]
  {
    let pair = review.pair
    let preview = review.preview
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: pair, path: preview.path)
    try requireSync(scope)
    guard !folderBackupRuns.running, ContinuousClock.now < preview.expires,
      pair.id == preview.pairID, preview.missingFolders.count <= 256
    else { throw FolderSyncPreview.Failure.stale }
    let account = try folderBackupsAccount(scope.session)
    let fresh = try await compare(scope, revision: preview.revision)
    var proposals: [FolderSyncPreview.FolderProposal] = []
    var seen = Set<FolderSyncPreview.FolderProposal.Source>()
    for row in preview.missingFolders {
      try requireSync(scope)
      guard !folderBackupRuns.running, ContinuousClock.now < preview.expires,
        fresh.rows.contains(where: {
          $0.name.utf8.elementsEqual(row.name.utf8) && $0.value == row.value
        })
      else { throw FolderSyncPreview.Failure.stale }
      let source = try await missingFolderSource(
        row.name, onDevice: row.value == .missingOnDevice, scope: scope, account: account)
      try requireSync(scope)
      let proposal = try preview.proposal(for: row, source: source)
      guard seen.insert(source).inserted else { throw FolderSyncPreview.Failure.overlap }
      try pair.requireNewFolder(proposal, in: scope.path)
      if case .device(let localID) = source {
        try await checkSyncAgainstBackups(
          pair, account: account, path: scope.path,
          additionalIdentity: localID)
      }
      proposals.append(proposal)
    }
    try requireSync(scope)
    guard !folderBackupRuns.running, ContinuousClock.now < preview.expires,
      try syncPairs(review.context).revision == preview.revision
    else { throw FolderSyncPreview.Failure.stale }
    return proposals
  }

  private func missingFolderSource(
    _ name: String, onDevice: Bool, scope: SyncScope, account: CloudAccount
  ) async throws -> FolderSyncPreview.FolderProposal.Source {
    let pair = scope.pair
    if onDevice {
      let client = makeClient(scope.session.account)
      let authorization = try await credential(scope.session.account)
      try requireSync(scope)
      let id = try await network {
        try await client.folderSyncChildID(
          name: name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
          credential: authorization, path: scope.path,
          requireCurrent: { try await self.requireSync(scope) })
      }
      return .cloud(Data(id.utf8))
    }
    let id = try await network {
      try pair.source.syncChildIdentity(
        name: name, account: account, expectedLineage: pair.lineage, path: scope.path)
    }
    return .device(id)
  }

  /// A separate, explicit review never grants permission to copy the contents.
  func createMissingFolders(
    _ selected: [FolderSyncPreview.FolderProposal], review: FolderSyncReviewSession,
    didBegin: @escaping @MainActor () -> Void = {},
    didVerify: @escaping @MainActor (Int) -> Void
  ) async throws {
    let preview = review.preview
    let scope = SyncScope(
      session: review.context, scene: review.scene, epoch: review.sceneRevision,
      permission: review.admission, pair: review.pair, path: preview.path)
    try requireSync(scope)
    let ordered = try preview.consumeFolders(
      selected, pairID: review.pair.id, revision: preview.revision)
    try review.pair.requireFolderCapacity(ordered.count)
    let admission = ScanBatchAdmission()
    let revoke: @Sendable () -> Void = { admission.revoke() }
    let work = try folderBackupRuns.start(revoke: revoke, syncScene: scope.scene) {
      var revision = preview.revision
      let fresh = try await self.compare(scope, revision: revision)
      let account = try self.folderBackupsAccount(scope.session)
      // Validate the entire selection before the first mkdir. A later transfer
      // can still fail, so each successful folder gets its own verified receipt.
      for proposal in ordered {
        try admission.require()
        try self.requireSync(scope)
        _ = try fresh.recheckFolder(proposal)
        try scope.pair.requireNewFolder(proposal, in: scope.path)
        let source = try await self.missingFolderSource(
          proposal.name, onDevice: proposal.onDevice, scope: scope, account: account)
        guard source == proposal.source else { throw FolderSyncPreview.Failure.stale }
        if case .device(let id) = source {
          try await self.checkSyncAgainstBackups(
            scope.pair, account: account, path: scope.path, additionalIdentity: id)
        }
      }
      for (index, proposal) in ordered.enumerated() {
        try admission.require()
        try self.requireSync(scope)
        let saved = try self.syncPairs(scope.session)
        guard saved.revision == revision, ContinuousClock.now < preview.expires,
          let pair = saved.pairs.first(where: { $0.id == scope.pair.id })
        else { throw FolderSyncPreview.Failure.stale }
        let current = SyncScope(
          session: scope.session, scene: scope.scene, epoch: scope.epoch,
          permission: scope.permission, pair: pair, path: scope.path)
        let confirmed: FolderSyncPreview
        if index == 0 {
          confirmed = fresh
        } else {
          confirmed = try await self.compare(current, revision: revision)
        }
        let bound = try confirmed.recheckFolder(proposal)
        didBegin()
        revision = try await self.createSyncFolder(
          bound, preview: confirmed, scope: current, admission: admission,
          deadline: preview.expires, automatic: false)
        didVerify(index + 1)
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

  func createSyncFolder(
    _ proposal: FolderSyncPreview.FolderProposal, preview: FolderSyncPreview, scope: SyncScope,
    admission: ScanBatchAdmission, deadline: ContinuousClock.Instant, automatic: Bool
  ) async throws -> UUID {
    let pair = scope.pair
    guard !pair.hasPendingDeviceFolder else { throw FolderSyncPreview.Failure.stale }
    let revision = preview.revision
    let account = try folderBackupsAccount(scope.session)
    let check: @Sendable () async throws -> Void = {
      try admission.require()
      try await self.requireSync(scope)
      guard ContinuousClock.now < deadline else { throw FolderSyncPreview.Failure.stale }
    }
    guard
      !automatic || (pair.createsDeviceFolders && proposal.onDevice)
    else { throw FolderSyncPreview.Failure.stale }
    let fresh = try await self.compare(scope, revision: revision, automatic: automatic)
    try await check()
    try preview.consumeFolder(proposal, against: fresh)
    try pair.requireNewFolder(proposal, in: scope.path)
    if case .device(let id) = proposal.source {
      try await self.checkSyncAgainstBackups(
        pair, account: account, path: scope.path, additionalIdentity: id)
    }
    let client =
      automatic
      ? OpenCloudClient(account: account, networkPolicy: .unmeteredUnconstrained)
      : self.makeClient(scope.session.account)
    let authorization = try await self.credential(scope.session.account, refreshOAuth: !automatic)
    try await check()
    guard try self.syncPairs(scope.session).revision == revision else {
      throw FolderSyncPreview.Failure.stale
    }
    let name = proposal.name
    let disk = try self.syncDisk()
    let pendingRevision: UUID
    if automatic {
      pendingRevision = try disk.beginAutomaticDeviceFolder(
        pair.id, proposal: proposal, parent: scope.path, for: account, revision: revision)
    } else {
      pendingRevision = revision
    }
    let path = try await self.network {
      let requireLocal: @Sendable () throws -> Void = {
        try admission.require()
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw FolderSyncPreview.Failure.stale }
      }
      let local: Data
      let remote: String
      switch proposal.source {
      case .cloud(let expected):
        remote = try await client.folderSyncChildID(
          name: name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
          credential: authorization, path: scope.path, requireCurrent: check)
        guard Data(remote.utf8) == expected else { throw FolderSyncPreview.Failure.stale }
        try await check()
        local = try pair.source.syncCreateEmptyFolder(
          name: name, account: account, expectedLineage: pair.lineage, path: scope.path,
          requireCurrent: requireLocal)
      case .device(let expected):
        guard !automatic else { throw FolderSyncPreview.Failure.manual }
        local = expected
        remote = try await client.folderSyncCreateEmptyFolder(
          name: name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
          credential: authorization, path: scope.path,
          recheckSource: {
            try requireLocal()
            guard
              try pair.source.syncChildIdentity(
                name: name, account: account, expectedLineage: pair.lineage, path: scope.path
              ) == expected
            else { throw FolderSyncPreview.Failure.stale }
          }, requireCurrent: check)
      }
      try await check()
      let confirmed = try await client.folderSyncChildID(
        name: name, space: pair.space, folder: pair.folder, folderID: pair.folderID,
        credential: authorization, path: scope.path, requireCurrent: check)
      try await check()
      guard confirmed.utf8.elementsEqual(remote.utf8),
        try pair.source.syncChildIdentity(
          name: name, account: account, expectedLineage: pair.lineage, path: scope.path
        ) == local
      else { throw FolderSyncPreview.Failure.stale }
      return try scope.path.appending(name: name, localID: local, remoteID: remote)
    }
    try await check()
    try await self.checkSyncAgainstBackups(pair, account: account, path: path)
    try await check()
    if automatic {
      return try disk.finishAutomaticDeviceFolder(
        pair.id, path: path, for: account, revision: pendingRevision)
    }
    return try disk.recordCreatedSyncFolder(
      pair.id, path: path, for: account, revision: revision)
  }
}
