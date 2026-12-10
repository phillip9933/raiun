import Foundation
import RaiunCore

struct FolderOfflineDownloadAccess: Identifiable, Sendable {
  let id = UUID()
  fileprivate let target: FileActionsTarget
  let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  var name: String { target.item.name }

  @MainActor
  init(item: CloudItem, store: AppStore, scene: AppLockSceneState.ID) throws {
    guard item.isFolder, !item.isEncryptedBoundary,
      let session = store.searchContext(), let space = store.selectedSpace,
      let revision = store.appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    target = FileActionsTarget(session: session, space: space, folder: store.folder, item: item)
    self.scene = scene
    self.revision = revision
    admission = try store.appLock.captureAdmission()
    try requireCurrent(in: store)
  }

  @MainActor
  func requireCurrent(in store: AppStore) throws {
    try Task.checkCancellation()
    try store.appLock.require(admission)
    guard !store.isUITest, store.appLock.ownerSceneRevision(scene) == revision,
      target.isCurrent(in: store), store.library.isAccountAdmitted(target.session.account.id)
    else { throw CancellationError() }
  }
}

struct FolderOfflineDownloadOffer: Identifiable, Sendable {
  let id = UUID()
  fileprivate let access: FolderOfflineDownloadAccess
  fileprivate let review: OrdinaryFolderOfflineReview
  @MainActor fileprivate final class Use {
    var consumed = false
  }
  fileprivate let use: Use

  var count: Int { review.files.count }
  var totalBytes: Int64 { review.totalBytes }
}

extension AppStore {
  func reviewFolderOffline(_ access: FolderOfflineDownloadAccess) async throws
    -> FolderOfflineDownloadOffer
  {
    try access.requireCurrent(in: self)
    let account = access.target.session.account
    let client = makeClient(account)
    let credential = try await self.credential(account)
    try access.requireCurrent(in: self)
    let result = try await network {
      try await client.reviewOrdinaryFolderOffline(
        access.target.item, in: access.target.space, credential: credential,
        requireCurrent: { try await access.requireCurrent(in: self) })
    }
    try access.requireCurrent(in: self)
    guard result.accountID.utf8.elementsEqual(account.id.utf8),
      FileVersionsContext.sameSpace(result.space, access.target.space),
      access.target.matches(result.root)
    else { throw CloudError.invalidResponse }
    return FolderOfflineDownloadOffer(access: access, review: result, use: .init())
  }

  func startFolderOffline(_ offer: FolderOfflineDownloadOffer) throws {
    let access = offer.access
    try access.requireCurrent(in: self)
    guard !offer.use.consumed, !ordinaryFileDownloads.running, offer.count > 0 else {
      throw CancellationError()
    }
    let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self else { throw CancellationError() }
      try access.requireCurrent(in: self)
    }
    let account = access.target.session.account
    let space = access.target.space
    let driver = OrdinaryFileBatchDownload.Driver(
      requireCurrent: requireCurrent,
      enqueue: { [weak self] item in
        guard let self else { throw CancellationError() }
        guard
          let transfer = try await self.enqueueCheckedOfflineDownload(
            item, in: space, account: account, requireCurrent: requireCurrent)
        else { throw CloudError.invalidResponse }
        return transfer
      })
    offer.use.consumed = true
    try ordinaryFileDownloads.startObserved(
      items: offer.review.files, driver: driver, scopeID: offer.id, store: self)
  }
}
