import Combine
import Foundation
import RaiunCore

/// The first batch slice shares the browser's existing bounded ordinary-file selection policy.
/// It does not persist a queue or admit another account/folder after capture.
struct OrdinaryFileFavoriteBatchScope: Sendable {
  static let maximumCount = OrdinaryFileBatchDownloadPolicy.maximumCount
  let id = UUID()
  let context: AccountSearchContext
  let targets: [FileActionsTarget]
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission

  @MainActor
  init(items: [CloudItem], store: AppStore, scene: AppLockSceneState.ID) throws {
    guard !store.isUITest, let context = store.searchContext(), let space = store.selectedSpace,
      let revision = store.appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    try OrdinaryFileBatchDownloadPolicy.validate(items, folder: store.folder ?? space.davRoot)
    self.context = context
    targets = items.map {
      FileActionsTarget(session: context, space: space, folder: store.folder, item: $0)
    }
    self.scene = scene
    sceneRevision = revision
    admission = try store.appLock.captureAdmission()
    try requireCurrent(in: store)
  }

  @MainActor
  func requireCurrent(in store: AppStore) throws {
    try Task.checkCancellation()
    try store.appLock.require(admission)
    guard !store.isUITest, store.appLock.ownerSceneRevision(scene) == sceneRevision,
      !store.recoveryRequired, !store.recoveryInProgress,
      targets.allSatisfy({ $0.isCurrent(in: store) })
    else { throw CancellationError() }
  }

  @MainActor
  func observeCancellation(in store: AppStore, ticket: UUID) -> [AnyCancellable] {
    let changed: @MainActor () -> Void = { [weak store] in
      Task { @MainActor [weak store] in
        guard let store, store.favorites.isCurrent(ticket, context: context) else { return }
        if (try? requireCurrent(in: store)) == nil { store.favorites.cancel() }
      }
    }
    return [
      store.objectWillChange.sink { _ in changed() },
      store.appLock.objectWillChange.sink { _ in changed() },
    ]
  }

}

extension AppStore {
  func captureOrdinaryFileFavoriteBatch(
    _ items: [CloudItem], scene: AppLockSceneState.ID
  ) throws -> OrdinaryFileFavoriteBatchScope {
    try OrdinaryFileFavoriteBatchScope(items: items, store: self, scene: scene)
  }
}
