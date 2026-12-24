import Foundation
import RaiunCore
import Synchronization
import UIKit

@MainActor
final class BulkFilesCopyReview: Identifiable {
  let id = UUID()
  let targets: [FileActionsTarget]
  let account: SavedAccount
  let source: BulkMutationFolder
  let sourcePath: String
  let unsupported: Set<UUID>
  let scene: AppLockSceneState.ID
  let admission: AppLockController.Admission
  private let signIn: UUID
  private let connectionRevision: UUID
  private var consumed = false

  init(targets: [FileActionsTarget], scene: AppLockSceneState.ID, store: AppStore) throws {
    guard !store.isUITest, let first = targets.first, let parent = store.breadcrumbs.last,
      targets.allSatisfy({ $0.isCurrent(in: store) }),
      store.appLock.ownerSceneRevision(scene) != nil
    else { throw CancellationError() }
    let folder = first.folder ?? first.space.davRoot
    guard folder.absoluteString.utf8.elementsEqual(parent.url.absoluteString.utf8),
      !parent.itemID.isEmpty
    else { throw CancellationError() }
    try OrdinaryBulkMutationPolicy.validate(targets.map(\.item), folder: folder)
    self.targets = targets
    account = first.session.account
    source = BulkMutationFolder(space: first.space, url: folder, itemID: parent.itemID)
    sourcePath = store.breadcrumbs.map(\.name).joined(separator: " / ")
    self.scene = scene
    admission = try store.appLock.captureAdmission()
    signIn = store.browserSignInRevision
    connectionRevision = store.browsingConnectionRevision
    unsupported = Set(
      targets.filter {
        !OCNoteExport.OrdinaryDestination.supports($0.item.name)
          || (try? OrdinaryFileCopyReader.validateSource($0.item)) == nil
      }.map(\.id))
  }

  /// An inactive scene can finish its picker, without authority to read or publish bytes.
  func contextIsCurrent(in store: AppStore) -> Bool {
    !store.isUITest && store.appLock.accepts(admission)
      && UIApplication.shared.isProtectedDataAvailable
      && store.browserSignInRevision == signIn
      && store.browsingConnectionRevision == connectionRevision
      && store.breadcrumbs.last?.url.absoluteString.utf8.elementsEqual(
        source.url.absoluteString.utf8)
        == true
      && store.breadcrumbs.last?.itemID.utf8.elementsEqual(source.itemID.utf8) == true
      && targets.allSatisfy { $0.isCurrent(in: store) }
  }

  func activeRevision(in store: AppStore) -> UUID? {
    guard UIApplication.shared.applicationState == .active, contextIsCurrent(in: store)
    else { return nil }
    return store.appLock.ownerSceneRevision(scene)
  }

  func consume(in store: AppStore, revision: UUID) throws {
    try Task.checkCancellation()
    guard !consumed, unsupported.isEmpty, activeRevision(in: store) == revision
    else { throw CancellationError() }
    consumed = true
  }
}

final class BulkFilesCopyLease: Sendable {
  private let active = Mutex(true)

  func revoke() { active.withLock { $0 = false } }

  func requireCurrent() throws {
    try Task.checkCancellation()
    guard active.withLock({ $0 }) else { throw CancellationError() }
  }
}

enum BulkFilesCopyOutcome: Equatable, Sendable {
  case saved, occupied, failed, uncertain, notStarted

  static func forExportFailure(_ error: Error) -> Self {
    switch error as? OCNoteExportError {
    case .destinationExists?: .occupied
    case .publishUncertain?, .cleanupFailed?: .uncertain
    default: .failed
    }
  }
}

@MainActor
enum BulkFilesCopyRun {
  static func execute(
    _ items: [CloudItem], requireCurrent: () throws -> Void,
    save: (CloudItem) async throws -> BulkFilesCopyOutcome,
    report: (Int, BulkFilesCopyOutcome) -> Void
  ) async {
    for (index, item) in items.enumerated() {
      do {
        try Task.checkCancellation()
        try requireCurrent()
        let result = try await save(item)
        report(index, result)
        // A non-collision failure can mean the source or destination no longer admits copies.
        if result != .saved && result != .occupied { return }
      } catch { return }
    }
  }
}
