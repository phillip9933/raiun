import Foundation
import RaiunCore

enum RelocationOperation: Sendable {
  case copy, move

  var title: String { self == .copy ? "Copy" : "Move" }
}

struct RelocationTarget: Identifiable, Sendable {
  let id = UUID()
  let account: SavedAccount
  let space: CloudSpace
  let folder: URL?
  let item: CloudItem
  let operation: RelocationOperation
  fileprivate let generation: UUID
}

enum RelocationError: LocalizedError {
  case unavailable, destinationRequired, outcomeUncertain

  var errorDescription: String? {
    switch self {
    case .unavailable: "This source changed. Cancel and choose the item again."
    case .destinationRequired: "Choose a different destination or name."
    case .outcomeUncertain:
      String(localized: "The server may have saved the change. Refresh before trying again.")
    }
  }
}

extension AppStore {
  func relocationTarget(item: CloudItem, operation: RelocationOperation) -> RelocationTarget? {
    guard contentIsReady, !loading, !recoveryRequired, !recoveryInProgress,
      !item.isEncryptedBoundary,
      let account = selectedAccount, accounts.contains(account),
      let space = selectedSpace, spaces.contains(space), items.contains(item)
    else { return nil }
    return RelocationTarget(
      account: account, space: space, folder: folder, item: item, operation: operation,
      generation: contextGeneration)
  }

  func relocationContextIsCurrent(_ target: RelocationTarget) -> Bool {
    contentIsReady && !recoveryRequired && !recoveryInProgress
      && contextGeneration == target.generation
      && selectedAccount == target.account && accounts.contains(target.account)
      && selectedSpace == target.space && spaces.contains(target.space) && folder == target.folder
  }

  func relocationSpaces(for target: RelocationTarget) throws -> [CloudSpace] {
    try requireRelocation(target)
    let client = makeClient(target.account)
    // Discovery excludes encrypted Spaces; the endpoint policy also rejects vault paths.
    return spaces.filter {
      (try? client.childURL(name: target.item.name, parent: $0.davRoot, in: $0)) != nil
    }
  }

  func relocationDestination(
    for target: RelocationTarget, space: CloudSpace, folder: URL, name: String
  ) throws -> URL {
    try requireRelocation(target)
    guard spaces.contains(space) else { throw RelocationError.unavailable }
    let destination = try makeClient(target.account).childURL(name: name, parent: folder, in: space)
    let sourceParts = target.item.url.pathComponents
    let destinationParts = destination.pathComponents
    guard sourceParts != destinationParts,
      !(target.item.isFolder && destinationParts.starts(with: sourceParts))
    else { throw RelocationError.destinationRequired }
    return destination
  }

  /// Destination navigation has its own state and never changes the Files selection.
  func relocationFolders(
    for target: RelocationTarget, space: CloudSpace, folder: URL
  ) async throws -> [CloudItem] {
    try requireRelocation(target)
    guard spaces.contains(space) else { throw RelocationError.unavailable }
    _ = try makeClient(target.account).childURL(name: target.item.name, parent: folder, in: space)
    let result: [CloudItem]
    #if DEBUG
      if isUITest {
        // DEV-LIMIT(IOS-001): Existing fixture metadata only; never ask for credentials or network.
        result =
          space == target.space && folder.pathComponents == target.folder?.pathComponents
          ? items : []
        return relocationFolders(result, excluding: target)
      }
    #endif
    let client = try makeBrowsingClient(target.account, admission: appLock.captureAdmission())
    let authorization = try await credential(target.account)
    try requireRelocation(target)
    result = try await network {
      try await client.children(in: space, folder: folder, credential: authorization)
    }
    try requireRelocation(target)
    return relocationFolders(result, excluding: target)
  }

  func relocate(
    _ target: RelocationTarget, to space: CloudSpace, folder: URL, name: String
  ) async throws {
    try requireRelocation(target)
    guard !isUITest else { throw RelocationError.unavailable }
    let destination = try relocationDestination(
      for: target, space: space, folder: folder, name: name)
    try beginRelocation(generation: target.generation)
    defer { endRelocation(generation: target.generation) }
    let change: OrdinaryFileChangeTransport.Change =
      target.operation == .copy
      ? .copy(to: destination, in: space.davRoot)
      : .move(to: destination, in: space.davRoot)
    let admission = try appLock.captureAdmission()
    let client = try await ordinaryFileChangeClient(
      target.account, admission: admission, change: change, target: target.item.url,
      in: target.space
    ) { [weak self] in
      guard let self else { return false }
      return self.relocationContextIsCurrent(target) && self.items.contains(target.item)
    }
    let authorization = try await credential(target.account)
    try requireRelocation(target)
    guard spaces.contains(space) else { throw RelocationError.unavailable }
    do {
      try await network {
        switch target.operation {
        case .copy:
          try await client.copy(
            item: target.item, to: destination, sourceSpace: target.space,
            destinationSpace: space, credential: authorization)
        case .move:
          try await client.move(
            item: target.item, to: destination, sourceSpace: target.space,
            destinationSpace: space, credential: authorization)
        }
      }
    } catch OrdinaryFileChangeTransport.WriteError.outcomeUncertain {
      throw RelocationError.outcomeUncertain
    } catch is CancellationError {
      reportRelocationMessage(
        "The operation stopped. Check the source and destination before trying again.", for: target)
      throw CancellationError()
    }
    try Task.checkCancellation()
    guard relocationContextIsCurrent(target) else { throw CancellationError() }
    do {
      let readClient = makeBrowsingClient(target.account, admission: admission)
      let result = try await network {
        try await readClient.children(
          in: target.space, folder: target.folder, credential: authorization)
      }
      try Task.checkCancellation()
      guard relocationContextIsCurrent(target) else { throw CancellationError() }
      publishRelocationItems(result, generation: target.generation)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      reportRelocationMessage(
        "The operation finished, but the source folder could not refresh. Pull down to refresh.",
        for: target)
    }
  }

  func reportRelocationMessage(_ text: String, for target: RelocationTarget) {
    guard relocationContextIsCurrent(target) else { return }
    message = text
  }

  private func requireRelocation(_ target: RelocationTarget) throws {
    try Task.checkCancellation()
    guard relocationContextIsCurrent(target), items.contains(target.item),
      !target.item.isEncryptedBoundary
    else { throw RelocationError.unavailable }
  }

  private func relocationFolders(_ result: [CloudItem], excluding target: RelocationTarget)
    -> [CloudItem]
  {
    result.filter {
      $0.isFolder && !$0.isEncryptedBoundary
        && !(target.item.isFolder
          && $0.url.pathComponents.starts(with: target.item.url.pathComponents))
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}
