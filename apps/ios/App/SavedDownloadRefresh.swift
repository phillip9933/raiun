import Foundation
import RaiunCore
import UIKit

@MainActor
final class SavedDownloadRefreshAccess: Identifiable {
  let id = UUID()
  let record: OfflineRecord
  let scene: AppLockSceneState.ID
  private let session: AccountSearchContext
  private let sceneRevision: UUID
  private let admission: AppLockController.Admission
  private var active = true

  init(record: OfflineRecord, store: AppStore, scene: AppLockSceneState.ID) throws {
    guard !record.item.isFolder, !record.item.isEncryptedBoundary,
      let session = store.searchContext(), let revision = store.appLock.ownerSceneRevision(scene),
      record.accountID.utf8.elementsEqual(session.account.id.utf8)
    else { throw CancellationError() }
    self.record = record
    self.scene = scene
    self.session = session
    sceneRevision = revision
    admission = try store.appLock.captureAdmission()
    try requireCurrent(in: store)
  }

  var account: SavedAccount { session.account }

  func scopeIsCurrent(in store: AppStore) -> Bool {
    active && !store.isUITest && store.searchContextIsCurrent(session)
      && store.appLock.accepts(admission)
      && store.appLock.ownerSceneRevision(scene) == sceneRevision
      && store.library.isAccountAdmitted(account.id)
      && UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable
  }

  func requireCurrent(in store: AppStore) throws {
    try Task.checkCancellation()
    guard scopeIsCurrent(in: store), store.library.offline.contains(record) else {
      throw CancellationError()
    }
  }

  func close() { active = false }
}

enum SavedDownloadRefreshOutcome: Sendable { case unchanged, updated, failed }

extension AppStore {
  func refreshSavedDownload(_ access: SavedDownloadRefreshAccess) async throws
    -> SavedDownloadRefreshOutcome
  {
    try access.requireCurrent(in: self)
    let account = access.account
    let record = access.record
    let authorization = try await credential(account)
    try access.requireCurrent(in: self)
    let client = OfflineDownloadRefreshClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self else { throw CancellationError() }
      try access.requireCurrent(in: self)
    }
    let reviewed = try await network {
      try await client.review(
        record, credential: authorization, requireCurrent: { try await requireCurrent() })
    }
    try requireCurrent()
    switch reviewed {
    case .unchanged: return .unchanged
    case .updated(let item, let space):
      guard
        let transfer = try await enqueueCheckedOfflineDownload(
          item, in: space, account: account, expecting: .exact(record),
          requireCurrent: requireCurrent)
      else { return .failed }
      let result = await withTaskCancellationHandler {
        await transfer.wait()
      } onCancel: {
        Task { @MainActor in transfer.cancel() }
      }
      try Task.checkCancellation()
      guard access.scopeIsCurrent(in: self) else { throw CancellationError() }
      return result == .saved ? .updated : .failed
    }
  }
}
