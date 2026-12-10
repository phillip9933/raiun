import Foundation
import RaiunCore
import Synchronization

struct OrdinaryCopyBatchScope: Identifiable, Sendable {
  let id = UUID()
  let context: AccountSearchContext
  let sources: [FileActionsTarget]
  let sourceFolderID: String
  let scene: AppLockSceneState.ID
  fileprivate let revision: UUID
  fileprivate let admission: AppLockController.Admission
  @MainActor fileprivate final class Presentation {
    enum Phase { case reviewing, running, settled }
    var phase: Phase = .reviewing
  }
  fileprivate let presentation: Presentation

  @MainActor fileprivate init(
    context: AccountSearchContext, sources: [FileActionsTarget], sourceFolderID: String,
    scene: AppLockSceneState.ID, revision: UUID, admission: AppLockController.Admission
  ) {
    self.context = context
    self.sources = sources
    self.sourceFolderID = sourceFolderID
    self.scene = scene
    self.revision = revision
    self.admission = admission
    presentation = Presentation()
  }
}

struct OrdinaryCopyBatchFolder: Identifiable, Sendable {
  var id: [Data] { [space.id, space.rootItemID, url.absoluteString, itemID].map { Data($0.utf8) } }
  let space: CloudSpace
  let url: URL
  let itemID: String
  let name: String
}

@MainActor
final class OrdinaryCopyBatchReview: Identifiable {
  let id = UUID()
  let scope: OrdinaryCopyBatchScope
  let destination: OrdinaryCopyBatchFolder
  let names: [String]
  fileprivate var submitted = false

  fileprivate init(
    scope: OrdinaryCopyBatchScope, destination: OrdinaryCopyBatchFolder, names: [String]
  ) {
    self.scope = scope
    self.destination = destination
    self.names = names
  }
}

struct OrdinaryCopyBatchResult: Equatable, Sendable {
  enum Stop: Equatable, Sendable { case cancelled, rejected, unconfirmed }
  let requested: Int
  var acknowledged = 0
  var stop: Stop?
  var refreshFailed = false

  var uncertain: Int { stop == .unconfirmed ? 1 : 0 }
  var rejected: Int { stop == .rejected ? 1 : 0 }
  var unattempted: Int { requested - acknowledged - uncertain - rejected }
}

extension AppStore {
  func captureOrdinaryCopyBatch(
    _ items: [CloudItem], ownerScene: AppLockSceneState.ID
  ) throws -> OrdinaryCopyBatchScope {
    guard !isUITest, let context = searchContext(), let space = selectedSpace,
      let revision = appLock.ownerSceneRevision(ownerScene)
    else { throw CancellationError() }
    let location = folder ?? space.davRoot
    let folderID: String
    if FileVersionsContext.sameURL(location, space.davRoot) {
      folderID = space.rootItemID
    } else if let breadcrumb = breadcrumbs.last,
      FileVersionsContext.sameURL(location, breadcrumb.url)
    {
      folderID = breadcrumb.itemID
    } else {
      throw CancellationError()
    }
    try OrdinaryFileBatchDownloadPolicy.validate(items, folder: location)
    let sources = items.map {
      FileActionsTarget(session: context, space: space, folder: folder, item: $0)
    }
    guard !folderID.isEmpty, sources.allSatisfy({ $0.isCurrent(in: self) }) else {
      throw CancellationError()
    }
    return OrdinaryCopyBatchScope(
      context: context, sources: sources, sourceFolderID: folderID, scene: ownerScene,
      revision: revision, admission: try appLock.captureAdmission())
  }

  func ordinaryCopyBatchUIIsCurrent(_ scope: OrdinaryCopyBatchScope) -> Bool {
    switch scope.presentation.phase {
    case .reviewing:
      return (try? requireOrdinaryCopyBatch(scope, running: false)) != nil
    case .running:
      return (try? requireOrdinaryCopyBatch(scope, running: true)) != nil
    case .settled:
      return ordinaryCopySourceContextIsCurrent(scope)
    }
  }

  func ordinaryCopyBatchRoots(_ scope: OrdinaryCopyBatchScope) throws -> [OrdinaryCopyBatchFolder] {
    try requireOrdinaryCopyBatch(scope, running: false)
    return spaces.filter { currentOrdinaryCopySpace($0) }.map {
      OrdinaryCopyBatchFolder(space: $0, url: $0.davRoot, itemID: $0.rootItemID, name: $0.name)
    }
  }

  func ordinaryCopyBatchFolders(
    in parent: OrdinaryCopyBatchFolder, scope: OrdinaryCopyBatchScope
  ) async throws -> [OrdinaryCopyBatchFolder] {
    let client = makeClient(scope.context.account)
    let credential = try await verifyOrdinaryCopyDestination(parent, scope: scope, client: client)
    let children = try await network {
      try await client.verifiedFolderChildren(
        at: parent.url, expectedID: parent.itemID, in: parent.space, credential: credential)
    }
    try requireOrdinaryCopyBatch(scope, running: false, destination: parent)
    guard children.count <= 512 else { throw CloudError.responseTooLarge }
    let folders = children.compactMap { child -> OrdinaryCopyBatchFolder? in
      guard child.isFolder, !child.isEncryptedBoundary, !child.id.isEmpty,
        !child.id.utf8.elementsEqual(parent.itemID.utf8),
        let url = try? client.childURL(name: child.name, parent: parent.url, in: parent.space),
        FileVersionsContext.sameURL(url, child.url)
          || FileVersionsContext.sameURL(
            url.appendingPathComponent("", isDirectory: true), child.url)
      else { return nil }
      return OrdinaryCopyBatchFolder(
        space: parent.space, url: child.url, itemID: child.id, name: child.name)
    }
    guard Set(folders.map { Data($0.itemID.utf8) }).count == folders.count,
      Set(folders.map { Data($0.url.absoluteString.utf8) }).count == folders.count
    else { throw CloudError.invalidResponse }
    return folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func reviewOrdinaryCopyBatch(
    _ scope: OrdinaryCopyBatchScope, to destination: OrdinaryCopyBatchFolder
  ) async throws -> OrdinaryCopyBatchReview {
    try requireOrdinaryCopyBatch(scope, running: false, destination: destination)
    let client = makeClient(scope.context.account)
    var urls: Set<Data> = []
    for source in scope.sources {
      let url = try client.childURL(
        name: source.item.name, parent: destination.url, in: destination.space)
      guard !FileVersionsContext.sameURL(source.item.url, url),
        urls.insert(Data(url.absoluteString.utf8)).inserted
      else { throw RelocationError.destinationRequired }
    }
    _ = try await verifyOrdinaryCopyDestination(destination, scope: scope, client: client)
    return OrdinaryCopyBatchReview(
      scope: scope, destination: destination, names: scope.sources.map { $0.item.name })
  }

  func runOrdinaryCopyBatch(_ review: OrdinaryCopyBatchReview) async throws
    -> OrdinaryCopyBatchResult
  {
    let scope = review.scope
    let destination = review.destination
    try requireOrdinaryCopyBatch(scope, running: false, destination: destination)
    guard !review.submitted, scope.presentation.phase == .reviewing, let first = scope.sources.first
    else { throw CancellationError() }
    try beginRelocation(generation: scope.context.generation)
    review.submitted = true
    scope.presentation.phase = .running
    defer {
      scope.presentation.phase = .settled
      endRelocation(generation: scope.context.generation)
    }

    var result = OrdinaryCopyBatchResult(requested: scope.sources.count)
    let client = makeClient(scope.context.account)
    for source in scope.sources {
      let started = Mutex(false)
      do {
        try requireOrdinaryCopyBatch(scope, running: true, destination: destination)
        let authorization = try await credential(scope.context.account)
        try requireOrdinaryCopyBatch(scope, running: true, destination: destination)
        try await network {
          try await client.copyReviewedOrdinaryFile(
            source.item, sourceSpace: source.space,
            sourceFolder: source.folder ?? source.space.davRoot,
            sourceFolderID: scope.sourceFolderID, destinationSpace: destination.space,
            destinationFolder: destination.url, destinationFolderID: destination.itemID,
            credential: authorization,
            requireCurrent: {
              try await self.requireOrdinaryCopyBatch(
                scope, running: true, destination: destination)
            }
          ) {
            try await self.requireOrdinaryCopyBatch(scope, running: true, destination: destination)
            started.withLock { $0 = true }
          }
        }
        result.acknowledged += 1
      } catch {
        result.stop = Self.ordinaryCopyBatchStop(error, submitted: started.withLock { $0 })
        break
      }
    }
    // Copy can affect displayed metadata. Publish at most once and only under the original owner.
    if result.acknowledged > 0 || result.uncertain > 0 {
      do {
        try requireOrdinaryCopyBatch(scope, running: true, destination: destination)
        let authorization = try await credential(scope.context.account)
        try requireOrdinaryCopyBatch(scope, running: true, destination: destination)
        let refreshed = try await network {
          try await client.children(
            in: first.space, folder: first.folder, credential: authorization)
        }
        try requireOrdinaryCopyBatch(scope, running: true, destination: destination)
        publishRelocationItems(refreshed, generation: scope.context.generation)
      } catch {
        result.refreshFailed = true
      }
    }
    return result
  }

  nonisolated static func ordinaryCopyBatchStop(
    _ error: any Error, submitted: Bool
  ) -> OrdinaryCopyBatchResult.Stop {
    // A validated conditional conflict is a refusal. Any other failed exchange
    // after the request boundary is uncertain, including owner cancellation.
    if submitted {
      if error as? ReviewedCopyError == .refusedCondition { return .rejected }
      return .unconfirmed
    }
    return error is CancellationError ? .cancelled : .rejected
  }

  private func verifyOrdinaryCopyDestination(
    _ destination: OrdinaryCopyBatchFolder, scope: OrdinaryCopyBatchScope, client: OpenCloudClient
  ) async throws -> AccessCredential {
    try requireOrdinaryCopyBatch(scope, running: false, destination: destination)
    let authorization = try await credential(scope.context.account)
    try requireOrdinaryCopyBatch(scope, running: false, destination: destination)
    try await network {
      try await client.verifyOrdinaryCopyFolder(
        destination.url, expectedID: destination.itemID, in: destination.space,
        credential: authorization
      ) {
        try await self.requireOrdinaryCopyBatch(scope, running: false, destination: destination)
      }
    }
    try requireOrdinaryCopyBatch(scope, running: false, destination: destination)
    return authorization
  }

  private func requireOrdinaryCopyBatch(
    _ scope: OrdinaryCopyBatchScope, running: Bool, destination: OrdinaryCopyBatchFolder? = nil
  ) throws {
    try Task.checkCancellation()
    guard loading == running, !running || scope.presentation.phase == .running,
      ordinaryCopySourceContextIsCurrent(scope),
      scope.sources.allSatisfy({ source in items.contains(where: source.matches) })
    else { throw CancellationError() }
    if let destination, !currentOrdinaryCopySpace(destination.space) || destination.itemID.isEmpty {
      throw CancellationError()
    }
  }

  private func ordinaryCopySourceContextIsCurrent(_ scope: OrdinaryCopyBatchScope) -> Bool {
    guard appLock.accepts(scope.admission), !isUITest, searchContextIsCurrent(scope.context),
      appLock.ownerSceneRevision(scope.scene) == scope.revision,
      let space = selectedSpace, let first = scope.sources.first,
      currentOrdinaryCopySpace(first.space), FileVersionsContext.sameSpace(space, first.space),
      FileVersionsContext.sameURL(folder ?? space.davRoot, first.folder ?? first.space.davRoot)
    else { return false }
    guard let folder, !FileVersionsContext.sameURL(folder, space.davRoot) else { return true }
    guard let crumb = breadcrumbs.last else { return false }
    return FileVersionsContext.sameURL(folder, crumb.url)
      && crumb.itemID.utf8.elementsEqual(scope.sourceFolderID.utf8)
  }

  private func currentOrdinaryCopySpace(_ space: CloudSpace) -> Bool {
    guard space.isPersonal == true || space.isProject == true else { return false }
    let matching = spaces.filter { $0.id.utf8.elementsEqual(space.id.utf8) }
    return matching.count == 1
      && matching.first.map { FileVersionsContext.sameSpace($0, space) } == true
  }
}
