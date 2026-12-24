import Foundation
import RaiunCore

/// A snapshot of visible ordinary saved copies admitted for one browser folder and owner scene.
struct LocalFileChecksAccess: Sendable {
  private let session: AccountSearchContext
  private let space: CloudSpace
  private let folder: URL
  private let folderID: Data?
  private let scene: AppLockSceneState.ID?
  private let revision: UUID?
  private let admission: AppLockController.Admission
  private let synthetic: Bool
  private let listingRevision: UUID?
  private let descendantIDs: Set<Data>
  private let candidates: [LocalFileChecks.Candidate]
  private let limited: Bool
  private let unverified: Int

  @MainActor
  init?(
    items: [CloudItem], scene: AppLockSceneState.ID?, store: AppStore,
    includeSubfolders: Bool = false, showHidden: Bool = false,
    includesFile: (CloudItem) -> Bool = { _ in true }
  ) {
    guard let session = store.searchContext(), let space = store.selectedSpace,
      let folder = store.folder, let admission = try? store.appLock.captureAdmission()
    else { return nil }
    let revision = scene.flatMap { store.appLock.ownerSceneRevision($0) }
    let synthetic = store.isUITest
    guard synthetic || revision != nil else { return nil }
    self.session = session
    self.space = space
    self.folder = folder
    self.folderID = store.breadcrumbs.last.map { Data($0.itemID.utf8) }
    self.scene = scene
    self.revision = revision
    self.admission = admission
    self.synthetic = synthetic
    self.listingRevision = includeSubfolders ? store.galleryListings.revision : nil

    if synthetic {
      // UI fixtures have no admitted private downloads.
      candidates = []
      descendantIDs = []
      limited = false
      unverified = 0
    } else {
      let accountID = session.account.id
      let records = Dictionary(
        grouping: store.library.offline.filter { record in
          record.accountID.utf8.elementsEqual(accountID.utf8)
            && record.spaceID.utf8.elementsEqual(space.id.utf8)
        }, by: { Data($0.item.id.utf8) })
      let descendants: [CloudItem]
      if includeSubfolders, let folderID = store.breadcrumbs.last?.itemID {
        descendants = store.galleryListings.cachedDescendantFiles(
          in: space, below: folder, folderID: folderID, showHidden: showHidden
        ).filter(includesFile)
      } else {
        descendants = []
      }
      let currentItems = items.filter { !$0.isFolder && !$0.isEncryptedBoundary }
      let inventory = currentItems + descendants
      let rows = Dictionary(grouping: inventory, by: { Data($0.id.utf8) })
      let directIDs = Set(currentItems.map { Data($0.id.utf8) })
      var candidates: [LocalFileChecks.Candidate] = []
      var unverified = 0
      var seen = Set<Data>()
      for item in inventory {
        let key = Data(item.id.utf8)
        guard seen.insert(key).inserted else { continue }
        guard let records = records[key], let versions = rows[key] else { continue }
        guard let item = versions.first, versions.count == 1,
          FileVersionsContext.ordinaryVersion(item),
          !directIDs.contains(key) || store.fileVersionsContext(for: item) != nil
        else {
          unverified += 1
          continue
        }
        let exact = records.filter { FileVersionsContext.sameSource($0.item, item) }
        guard exact.count == 1, let record = exact.first else {
          unverified += 1
          continue
        }
        candidates.append(LocalFileChecks.Candidate(item: item, record: record))
        if candidates.count > LocalFileChecks.maximumCandidates { break }
      }
      limited = candidates.count > LocalFileChecks.maximumCandidates
      self.unverified = unverified
      let selected = Array(candidates.prefix(LocalFileChecks.maximumCandidates))
      self.candidates = selected
      self.descendantIDs = Set(selected.map { Data($0.item.id.utf8) }).subtracting(directIDs)
    }
  }

  @MainActor
  private func scopeIsCurrent(in store: AppStore) -> Bool {
    guard !store.loading, store.folderSignInFailure == nil, store.appLock.accepts(admission),
      store.searchContextIsCurrent(session),
      store.isUITest == synthetic,
      listingRevision.map({ $0 == store.galleryListings.revision }) ?? true,
      store.selectedSpace.map({ FileVersionsContext.sameSpace($0, space) }) == true,
      store.folder.map({ FileVersionsContext.sameURL($0, folder) }) == true,
      store.breadcrumbs.last.map({ Data($0.itemID.utf8) }) == folderID
    else { return false }
    if synthetic { return true }
    guard let scene, let revision else { return false }
    return store.appLock.ownerSceneRevision(scene) == revision
  }

  @MainActor
  func isCurrent(in store: AppStore) -> Bool {
    guard scopeIsCurrent(in: store) else { return false }
    guard !candidates.isEmpty else { return true }
    let current = Dictionary(grouping: store.items, by: { Data($0.id.utf8) })
    let records = Set(store.library.offline)
    return candidates.allSatisfy { candidate in
      records.contains(candidate.record)
        && (isNested(candidate.item)
          || current[Data(candidate.item.id.utf8)]?.contains(where: {
            FileVersionsContext.sameCapturedItem($0, candidate.item)
          }) == true)
    }
  }

  func isNested(_ item: CloudItem) -> Bool {
    descendantIDs.contains(Data(item.id.utf8))
  }

  @MainActor
  func openSavedCopy(of item: CloudItem, in store: AppStore) throws {
    guard isNested(item), isCurrent(in: store),
      let candidate = candidates.first(where: { FileVersionsContext.sameSource($0.item, item) })
    else { throw CancellationError() }
    try store.presentLocalPreview(candidate.record, whileCurrent: { isCurrent(in: store) })
  }

  @MainActor
  func run(_ mode: LocalFileChecks.Mode, in store: AppStore) async throws -> LocalFileChecks.Result
  {
    let mode = try mode.validated()
    try Task.checkCancellation()
    guard isCurrent(in: store) else { throw CancellationError() }
    guard !candidates.isEmpty else {
      return LocalFileChecks.Result(groups: [], skipped: unverified, isLimited: limited)
    }
    let accountID = session.account.id
    let root = try store.library.offlineInspectionRoot(accountID: accountID, admission: admission)
    let checkScope: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard scopeIsCurrent(in: store) else { throw CancellationError() }
    }
    let check: @MainActor @Sendable (LocalFileChecks.Candidate) throws -> Void = { candidate in
      try checkScope()
      guard isNested(candidate.item) || store.fileVersionsContext(for: candidate.item) != nil,
        store.library.offline.contains(candidate.record)
      else {
        throw CancellationError()
      }
    }
    // The App Lock operation registry cancels and joins this worker before retiring access.
    let result = try await store.network {
      let reader = Task.detached(priority: .utility) {
        try Task.checkCancellation()
        guard let first = candidates.first else { throw CancellationError() }
        try await check(first)
        let urls: [String: URL]
        do {
          urls = try OfflineCatalog(root: root).inspectionURLs(
            for: candidates.map(\.record), accountID: accountID)
        } catch {
          try Task.checkCancellation()
          urls = [:]
        }
        return try await LocalFileChecks.run(
          mode, candidates: candidates, urls: urls, isLimited: limited, requireScope: checkScope,
          requireCurrent: check)
      }
      return try await withTaskCancellationHandler {
        try await reader.value
      } onCancel: {
        reader.cancel()
      }
    }
    try Task.checkCancellation()
    guard isCurrent(in: store) else { throw CancellationError() }
    return LocalFileChecks.Result(
      groups: result.groups, skipped: result.skipped + unverified, isLimited: result.isLimited)
  }
}
