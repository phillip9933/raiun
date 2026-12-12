import Foundation
import RaiunCore

/// A snapshot of visible ordinary saved copies admitted for one browser folder and owner scene.
struct LocalFileChecksAccess: Sendable {
  private let session: AccountSearchContext
  private let space: CloudSpace
  private let folder: URL
  private let scene: AppLockSceneState.ID?
  private let revision: UUID?
  private let admission: AppLockController.Admission
  private let synthetic: Bool
  private let candidates: [LocalFileChecks.Candidate]
  private let limited: Bool
  private let unverified: Int

  @MainActor
  init?(items: [CloudItem], scene: AppLockSceneState.ID?, store: AppStore) {
    guard let session = store.searchContext(), let space = store.selectedSpace,
      let folder = store.folder, let admission = try? store.appLock.captureAdmission()
    else { return nil }
    let revision = scene.flatMap { store.appLock.ownerSceneRevision($0) }
    let synthetic = store.isUITest
    guard synthetic || revision != nil else { return nil }
    self.session = session
    self.space = space
    self.folder = folder
    self.scene = scene
    self.revision = revision
    self.admission = admission
    self.synthetic = synthetic

    if synthetic {
      // UI fixtures have no admitted private downloads.
      candidates = []
      limited = false
      unverified = 0
    } else {
      let accountID = session.account.id
      let records = Dictionary(
        grouping: store.library.offline.filter { record in
          record.accountID.utf8.elementsEqual(accountID.utf8)
            && record.spaceID.utf8.elementsEqual(space.id.utf8)
        }, by: { Data($0.item.id.utf8) })
      var seen = Set<Data>()
      var candidates: [LocalFileChecks.Candidate] = []
      var unverified = 0
      for item in items {
        let key = Data(item.id.utf8)
        guard seen.insert(key).inserted, let records = records[key] else { continue }
        guard let source = store.fileVersionsContext(for: item) else {
          unverified += 1
          continue
        }
        let exact = records.filter { SavedPhotoDetailsAccess.matches($0, source: source) }
        guard exact.count == 1, let record = exact.first else {
          unverified += 1
          continue
        }
        candidates.append(LocalFileChecks.Candidate(item: item, record: record))
        if candidates.count > LocalFileChecks.maximumCandidates { break }
      }
      limited = candidates.count > LocalFileChecks.maximumCandidates
      self.unverified = unverified
      self.candidates = Array(candidates.prefix(LocalFileChecks.maximumCandidates))
    }
  }

  @MainActor
  private func scopeIsCurrent(in store: AppStore) -> Bool {
    guard !store.loading, store.folderSignInFailure == nil, store.appLock.accepts(admission),
      store.searchContextIsCurrent(session),
      store.isUITest == synthetic,
      store.selectedSpace.map({ FileVersionsContext.sameSpace($0, space) }) == true,
      store.folder.map({ FileVersionsContext.sameURL($0, folder) }) == true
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
        && current[Data(candidate.item.id.utf8)]?.contains(where: {
          FileVersionsContext.sameCapturedItem($0, candidate.item)
        }) == true
    }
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
      guard store.fileVersionsContext(for: candidate.item) != nil,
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
