import Foundation
import RaiunCore

enum BulkFileOperation: Sendable {
  case copy, move, delete
}

struct BulkMutationFolder: Sendable, Equatable {
  let space: CloudSpace
  let url: URL
  let itemID: String

  static func root(_ space: CloudSpace) -> Self {
    Self(space: space, url: space.davRoot, itemID: space.rootItemID)
  }

  func isCurrent(in spaces: [CloudSpace]) -> Bool {
    spaces.contains {
      $0 == space
        && $0.id.utf8.elementsEqual(space.id.utf8)
        && $0.rootItemID.utf8.elementsEqual(space.rootItemID.utf8)
        && $0.davRoot.absoluteString.utf8.elementsEqual(space.davRoot.absoluteString.utf8)
    }
  }
}

@MainActor
final class BulkFileMutationReview: Identifiable {
  let id = UUID()
  let operation: BulkFileOperation
  let source: BulkMutationFolder
  let sourcePath: String
  let account: SavedAccount
  let generation: UUID
  let admission: AppLockController.Admission
  let targets: [FileActionsTarget]
  private let scene: AppLockSceneState.ID
  private let sceneRevision: UUID
  private let signInRevision: UUID
  private let connectionRevision: UUID
  private var consumed = false

  init(
    operation: BulkFileOperation, targets: [FileActionsTarget], scene: AppLockSceneState.ID,
    store: AppStore
  ) throws {
    guard !store.isUITest, let first = targets.first, let parent = store.breadcrumbs.last,
      let sceneRevision = store.appLock.ownerSceneRevision(scene), !store.loading
    else { throw CancellationError() }
    let sourceURL = first.folder ?? first.space.davRoot
    guard sourceURL.absoluteString.utf8.elementsEqual(parent.url.absoluteString.utf8),
      !parent.itemID.isEmpty,
      targets.allSatisfy({ $0.isCurrent(in: store) })
    else { throw CancellationError() }
    try OrdinaryBulkMutationPolicy.validate(targets.map(\.item), folder: sourceURL)
    self.operation = operation
    self.targets = targets
    self.scene = scene
    self.sceneRevision = sceneRevision
    source = BulkMutationFolder(space: first.space, url: sourceURL, itemID: parent.itemID)
    sourcePath = store.breadcrumbs.map(\.name).joined(separator: " / ")
    account = first.session.account
    generation = first.session.generation
    admission = try store.appLock.captureAdmission()
    signInRevision = store.browserSignInRevision
    connectionRevision = store.browsingConnectionRevision
    try requireContext(in: store)
  }

  func contextIsCurrent(in store: AppStore) -> Bool {
    let session = targets[0].session
    return !store.isUITest && store.searchContextIsCurrent(session)
      && store.appLock.accepts(admission)
      && store.appLock.ownerSceneRevision(scene) == sceneRevision
      && store.browserSignInRevision == signInRevision
      && store.browsingConnectionRevision == connectionRevision
      && source.isCurrent(in: store.spaces)
      && store.selectedSpace?.id.utf8.elementsEqual(source.space.id.utf8) == true
      && store.breadcrumbs.last?.url.absoluteString.utf8.elementsEqual(
        source.url.absoluteString.utf8)
        == true
      && store.breadcrumbs.last?.itemID.utf8.elementsEqual(source.itemID.utf8) == true
  }

  func requireContext(in store: AppStore) throws {
    try Task.checkCancellation()
    guard contextIsCurrent(in: store) else { throw CancellationError() }
  }

  func requireTargets(in store: AppStore) throws {
    try requireContext(in: store)
    guard targets.allSatisfy({ $0.isCurrent(in: store, allowLoading: true) })
    else { throw CancellationError() }
  }

  func consume(in store: AppStore) throws {
    try requireTargets(in: store)
    guard !consumed, !store.loading else { throw CancellationError() }
    consumed = true
  }
}

enum BulkFileMutationOutcome: Equatable, Sendable {
  case completed, refused, uncertain, notStarted

  /// An incomplete or failed response after dispatch cannot prove no mutation.
  static func rejected(_ error: Error, submitted: Bool) -> Self {
    guard submitted else { return .refused }
    if case CloudError.http(let status) = error,
      [400, 401, 403, 404, 405, 409, 412, 415, 422, 423, 428, 429].contains(status)
    {
      return .refused
    }
    return .uncertain
  }
}

struct BulkFileMutationReport: Sendable {
  var outcomes: [BulkFileMutationOutcome]
  var refreshRequired = false

  @MainActor
  static func run(
    _ items: [CloudItem], requireCurrent: () throws -> Void,
    perform: (CloudItem) async throws -> BulkFileMutationOutcome,
    progress: (Int) -> Void
  ) async -> Self {
    var report = Self(outcomes: Array(repeating: .notStarted, count: items.count))
    for (index, item) in items.enumerated() {
      do {
        try Task.checkCancellation()
        try requireCurrent()
        let outcome = try await perform(item)
        report.outcomes[index] = outcome
        progress(index + 1)
        if outcome == .uncertain { break }
      } catch { break }
    }
    return report
  }
}
