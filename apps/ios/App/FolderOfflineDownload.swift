import Foundation
import RaiunCore

struct FolderOfflineDownloadAccess: Identifiable, Sendable {
  fileprivate enum Source: Sendable {
    case browser(FileActionsTarget)
    case pin(OfflineFolderPin)
  }

  let id = UUID()
  fileprivate let source: Source
  fileprivate let session: AccountSearchContext
  let scene: AppLockSceneState.ID
  private let revision: UUID
  private let connectionRevision: UUID
  fileprivate let admission: AppLockController.Admission

  var name: String {
    switch source {
    case .browser(let target): target.item.name
    case .pin(let pin): pin.displayName
    }
  }

  fileprivate var folderURL: URL {
    switch source {
    case .browser(let target): target.item.url
    case .pin(let pin): pin.folderURL
    }
  }

  var isPinReview: Bool {
    if case .pin = source { return true }
    return false
  }

  @MainActor
  init(item: CloudItem, store: AppStore, scene: AppLockSceneState.ID) throws {
    guard item.isFolder, !item.isEncryptedBoundary,
      let session = store.searchContext(), let space = store.selectedSpace
    else { throw CancellationError() }
    let target = FileActionsTarget(session: session, space: space, folder: store.folder, item: item)
    try self.init(source: .browser(target), session: session, store: store, scene: scene)
  }

  @MainActor
  init(pin: OfflineFolderPin, store: AppStore, scene: AppLockSceneState.ID) throws {
    guard let session = store.searchContext() else { throw CancellationError() }
    try self.init(source: .pin(pin), session: session, store: store, scene: scene)
  }

  @MainActor
  private init(
    source: Source, session: AccountSearchContext, store: AppStore, scene: AppLockSceneState.ID
  ) throws {
    guard let revision = store.appLock.ownerSceneRevision(scene) else { throw CancellationError() }
    self.source = source
    self.session = session
    self.scene = scene
    self.revision = revision
    connectionRevision = store.browsingConnectionRevision
    admission = try store.appLock.captureAdmission()
    try requireCurrent(in: store)
  }

  @MainActor
  func requireCurrent(in store: AppStore) throws {
    try Task.checkCancellation()
    try store.appLock.require(admission)
    guard !store.isUITest, store.appLock.ownerSceneRevision(scene) == revision,
      store.browsingConnectionRevision == connectionRevision,
      store.searchContextIsCurrent(session), store.library.isAccountAdmitted(session.account.id)
    else { throw CancellationError() }
    switch source {
    case .browser(let target):
      guard target.isCurrent(in: store) else { throw CancellationError() }
    case .pin(let pin):
      guard pin.accountID.utf8.elementsEqual(session.account.id.utf8),
        store.library.offlineFolderPins.contains(pin)
      else { throw CancellationError() }
    }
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

  func matches(_ pin: OfflineFolderPin) -> Bool {
    pin.accountID.utf8.elementsEqual(review.accountID.utf8)
      && pin.spaceID.utf8.elementsEqual(review.space.id.utf8)
      && pin.folderID.utf8.elementsEqual(review.root.id.utf8)
      && pin.folderURL.absoluteString.utf8.elementsEqual(review.root.url.absoluteString.utf8)
  }
}

extension AppStore {
  func reviewFolderOffline(_ access: FolderOfflineDownloadAccess) async throws
    -> FolderOfflineDownloadOffer
  {
    try access.requireCurrent(in: self)
    let account = access.session.account
    let transport = browsingTransport(account, admission: access.admission) {
      try access.requireCurrent(in: self)
    }.forFolderReads(at: access.folderURL)
    let client = OpenCloudClient(account: makeClient(account).account, transport: transport)
    let credential = try await self.credential(account)
    try access.requireCurrent(in: self)
    let result: OrdinaryFolderOfflineReview = try await network {
      let requireCurrent: @Sendable () async throws -> Void = {
        try await access.requireCurrent(in: self)
      }
      switch access.source {
      case .browser(let target):
        return try await client.reviewOrdinaryFolderOffline(
          target.item, in: target.space, credential: credential, requireCurrent: requireCurrent)
      case .pin(let pin):
        return try await client.reviewPinnedFolderOffline(
          pin, credential: credential, requireCurrent: requireCurrent)
      }
    }
    try access.requireCurrent(in: self)
    guard result.accountID.utf8.elementsEqual(account.id.utf8) else {
      throw CloudError.invalidResponse
    }
    switch access.source {
    case .browser(let target):
      guard FileVersionsContext.sameSpace(result.space, target.space), target.matches(result.root)
      else { throw CloudError.invalidResponse }
    case .pin(let pin):
      guard result.space.id.utf8.elementsEqual(pin.spaceID.utf8),
        result.root.id.utf8.elementsEqual(pin.folderID.utf8),
        result.root.url.absoluteString.utf8.elementsEqual(pin.folderURL.absoluteString.utf8)
      else { throw CloudError.invalidResponse }
    }
    return FolderOfflineDownloadOffer(access: access, review: result, use: .init())
  }

  func pinReviewedOfflineFolder(_ offer: FolderOfflineDownloadOffer) throws {
    let access = offer.access
    try access.requireCurrent(in: self)
    guard !access.isPinReview else { throw CancellationError() }
    let review = offer.review
    try library.pinOfflineFolder(
      OfflineFolderPin(
        accountID: review.accountID, spaceID: review.space.id, folderID: review.root.id,
        folderURL: review.root.url, displayName: review.root.name),
      admission: access.admission)
  }

  func unpinOfflineFolder(_ access: FolderOfflineDownloadAccess) throws {
    try access.requireCurrent(in: self)
    guard case .pin(let pin) = access.source else { throw CancellationError() }
    try library.unpinOfflineFolder(pin, admission: access.admission)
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
    let account = access.session.account
    let space = offer.review.space
    let originalCopies = access.isPinReview ? library.offline : []
    let driver = OrdinaryFileBatchDownload.Driver(
      requireCurrent: requireCurrent,
      enqueue: { [weak self] item in
        guard let self else { throw CancellationError() }
        let initial = Self.folderDownloadCopies(
          originalCopies, of: item, in: space, account: account)
        guard initial.count <= 1,
          initial.first.map({
            $0.item.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8)
          }) ?? true
        else { throw OfflineCatalogError.invalidRecord }
        guard
          let transfer = try await self.enqueueCheckedOfflineDownload(
            item, in: space, account: account, replacing: initial.first,
            requireCurrent: { [weak self] in
              try requireCurrent()
              if access.isPinReview {
                guard let self,
                  Self.folderDownloadCopies(
                    self.library.offline, of: item, in: space, account: account)
                    == initial
                else { throw CancellationError() }
              }
            })
        else { throw CloudError.invalidResponse }
        return transfer
      })
    offer.use.consumed = true
    try ordinaryFileDownloads.startObserved(
      items: offer.review.files, driver: driver, scopeID: offer.id, store: self)
  }

  private static func folderDownloadCopies(
    _ records: [OfflineRecord], of item: CloudItem, in space: CloudSpace, account: SavedAccount
  ) -> [OfflineRecord] {
    records.filter {
      $0.accountID.utf8.elementsEqual(account.id.utf8)
        && $0.spaceID.utf8.elementsEqual(space.id.utf8)
        && $0.item.id.utf8.elementsEqual(item.id.utf8)
    }
  }
}
