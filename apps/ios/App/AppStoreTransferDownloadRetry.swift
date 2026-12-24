import Foundation
import RaiunCore

struct TransferDownloadRetryScope: Sendable {
  let id = UUID()
  let entry: TransferEntry
  let account: SavedAccount
  let generation: UUID
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let connectionRevision: UUID
  let admission: AppLockController.Admission
}

@MainActor
private final class TransferDownloadRetryReceipt {
  var outcome = OrdinaryFileBatchDownload.Outcome.failed
  func settle(_ status: TransferEntry.Status) {
    switch status {
    case .completed: outcome = .saved
    case .cancelled: outcome = .cancelled
    default: outcome = .failed
    }
  }
}

extension AppStore {
  func captureTransferDownloadRetry(
    _ entry: TransferEntry, scene: AppLockSceneState.ID
  ) throws -> TransferDownloadRetryScope {
    guard TransferDownloadRetryPolicy.eligible(entry),
      !TransferDownloadRetryPolicy.alreadySaved(entry, records: library.offline),
      let account = selectedAccount,
      let revision = appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    let scope = TransferDownloadRetryScope(
      entry: entry, account: account, generation: contextGeneration,
      scene: scene, sceneRevision: revision, connectionRevision: browsingConnectionRevision,
      admission: try appLock.captureAdmission())
    try requireTransferDownloadRetry(scope)
    return scope
  }

  func transferDownloadRetryIsCurrent(_ scope: TransferDownloadRetryScope) -> Bool {
    (try? requireTransferDownloadRetry(scope)) != nil
  }

  private func requireTransferDownloadRetry(_ scope: TransferDownloadRetryScope) throws {
    try Task.checkCancellation()
    try appLock.require(scope.admission)
    guard !isUITest, contentIsReady, !loading, !recoveryRequired, !recoveryInProgress,
      contextGeneration == scope.generation,
      browsingConnectionRevision == scope.connectionRevision,
      appLock.ownerSceneRevision(scope.scene) == scope.sceneRevision,
      let account = selectedAccount, TransferDownloadRetryPolicy.same(account, scope.account),
      accounts.contains(where: { TransferDownloadRetryPolicy.same($0, scope.account) }),
      scope.entry.accountID.utf8.elementsEqual(account.id.utf8),
      library.isAccountAdmitted(account.id),
      !library.pendingLocalRecoveryAccounts.contains(account.id),
      TransferDownloadRetryPolicy.eligible(scope.entry),
      library.transfers.contains(where: { TransferDownloadRetryPolicy.same($0, scope.entry) })
    else { throw CancellationError() }
  }

  func transferDownloadRetryDriver(
    _ scope: TransferDownloadRetryScope
  ) -> OrdinaryFileBatchDownload.Driver {
    .init(
      requireCurrent: { [weak self] in
        guard let self else { throw CancellationError() }
        try self.requireTransferDownloadRetry(scope)
      },
      enqueue: { [weak self] item in
        guard let self else { throw CancellationError() }
        try self.requireTransferDownloadRetry(scope)
        guard !TransferDownloadRetryPolicy.alreadySaved(scope.entry, records: self.library.offline)
        else { return nil }
        guard TransferDownloadRetryPolicy.same(item, scope.entry.item) else {
          throw CancellationError()
        }
        let transport = self.browsingTransport(scope.account, admission: scope.admission) {
          try self.requireTransferDownloadRetry(scope)
        }
        let client = OpenCloudClient(
          account: self.makeClient(scope.account).account, transport: transport)
        let authorization = try await self.credential(scope.account)
        try self.requireTransferDownloadRetry(scope)
        let request = try await self.network {
          try await client.checkedDownloadRequest(
            for: scope.entry.item, in: scope.entry.space, credential: authorization)
        }
        try self.requireTransferDownloadRetry(scope)
        guard !TransferDownloadRetryPolicy.alreadySaved(scope.entry, records: self.library.offline)
        else { return nil }
        let receipt = TransferDownloadRetryReceipt()
        guard
          let id = self.library.download(
            item: scope.entry.item, space: scope.entry.space, account: scope.account,
            request: request,
            using: transport.downloader(for: scope.entry.item.url, in: scope.entry.space.davRoot),
            requireCurrent: { [weak self] in
              guard let self else { throw CancellationError() }
              try self.requireTransferDownloadRetry(scope)
            }, onSettled: { receipt.settle($0) })
        else { return nil }
        let library = self.library
        return .init(
          id: id,
          wait: {
            await library.waitForAccountTask(id)
            return receipt.outcome
          }, cancel: { library.cancel(id) })
      })
  }
}
