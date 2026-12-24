import Foundation
import RaiunCore

extension AppStore {
  func browseBulkMutationDestination(_ folder: BulkMutationFolder, review: BulkFileMutationReview)
    async throws -> [CloudItem]
  {
    try review.requireTargets(in: self)
    guard !loading, folder.isCurrent(in: spaces) else { throw CancellationError() }
    let transport = browsingTransport(review.account, admission: review.admission) { [weak self] in
      guard let self, !self.loading, folder.isCurrent(in: self.spaces)
      else { throw CancellationError() }
      try review.requireTargets(in: self)
    }.forFolderReads(at: folder.url)
    let client = OpenCloudClient(account: makeClient(review.account).account, transport: transport)
    let authorization = try await credential(review.account)
    try review.requireTargets(in: self)
    let children = try await network {
      try await client.bulkMutationFolder(
        folder.url, expectedID: folder.itemID, space: folder.space, credential: authorization)
    }
    try review.requireTargets(in: self)
    return children.filter { child in
      child.isFolder && !child.isEncryptedBoundary
        && !review.targets.contains { target in
          target.item.isFolder
            && child.url.pathComponents.starts(with: target.item.url.pathComponents)
        }
    }
  }

  func bulkMutationDestinationIsValid(_ folder: BulkMutationFolder, review: BulkFileMutationReview)
    -> Bool
  {
    guard folder.isCurrent(in: spaces), !folder.itemID.isEmpty else { return false }
    let client = makeClient(review.account)
    return review.targets.allSatisfy { target in
      guard
        let child = try? client.childURL(
          name: target.item.name, parent: folder.url, in: folder.space)
      else { return false }
      return child.pathComponents != target.item.url.pathComponents
        && !(target.item.isFolder
          && child.pathComponents.starts(with: target.item.url.pathComponents))
    }
  }

  func applyBulkFileMutation(
    _ review: BulkFileMutationReview, destination: BulkMutationFolder?, progress: (Int) -> Void
  ) async throws -> BulkFileMutationReport {
    guard
      review.operation == .delete
        ? destination == nil
        : destination.map({ bulkMutationDestinationIsValid($0, review: review) }) == true
    else { throw RelocationError.destinationRequired }
    try review.consume(in: self)
    try beginRelocation(generation: review.generation)
    defer { endRelocation(generation: review.generation) }

    let check: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self else { throw CancellationError() }
      try review.requireTargets(in: self)
      if let destination, !destination.isCurrent(in: self.spaces) { throw CancellationError() }
    }
    let connection =
      try await foregroundFileChangeConnection(
        review.account, admission: review.admission,
        isCurrent: { (try? check()) != nil })
      ?? ForegroundFileChangeConnection(
        server: review.account.server, route: nil, requireCurrent: { try await check() })
    let authorization = try await credential(review.account)
    try check()

    var report = await BulkFileMutationReport.run(
      review.targets.map(\.item), requireCurrent: check,
      perform: { item in
        try await self.applyBulkFileMutationItem(
          item, review: review, destination: destination, connection: connection,
          authorization: authorization, requireCurrent: check)
      }, progress: progress)
    guard !Task.isCancelled, review.contextIsCurrent(in: self) else {
      report.refreshRequired = true
      return report
    }
    do {
      let client = OpenCloudClient(
        account: makeClient(review.account).account,
        transport: browsingTransport(review.account, admission: review.admission) { [weak self] in
          guard let self else { throw CancellationError() }
          try review.requireContext(in: self)
        }.forFolderReads(at: review.source.url))
      let source = review.source
      let children = try await network {
        try await client.bulkMutationFolder(
          source.url, expectedID: source.itemID, space: source.space, credential: authorization,
          includeCreationDate: true)
      }
      try review.requireContext(in: self)
      publishRelocationItems(
        children.filter { !$0.isEncryptedBoundary }, generation: review.generation)
    } catch { report.refreshRequired = true }
    return report
  }

  private func applyBulkFileMutationItem(
    _ item: CloudItem, review: BulkFileMutationReview, destination: BulkMutationFolder?,
    connection: ForegroundFileChangeConnection, authorization: AccessCredential,
    requireCurrent: @MainActor () throws -> Void
  ) async throws -> BulkFileMutationOutcome {
    let source = review.source
    let operation = review.operation
    let account = makeClient(review.account)
    let placement = try destination.map {
      try account.childURL(name: item.name, parent: $0.url, in: $0.space)
    }
    let change: OrdinaryFileChangeTransport.Change
    switch (operation, destination, placement) {
    case (.copy, let folder?, let url?): change = .copy(to: url, in: folder.space.davRoot)
    case (.move, let folder?, let url?): change = .move(to: url, in: folder.space.davRoot)
    case (.delete, nil, nil): change = .delete
    default: throw CloudError.invalidEndpoint
    }
    let transport = try connection.transport(change, target: item.url, in: source.space)
    let client = OpenCloudClient(account: account.account, transport: transport)
    do {
      try await networkMutation(
        {
          try await client.applyBulkFileMutation(
            item, source: source, destination: destination, placement: placement,
            operation: operation, credential: authorization)
        }, onRetired: { _ in RelocationError.outcomeUncertain })
      return .completed
    } catch {
      if !transport.hasSubmitted {
        if error is CancellationError { throw error }
        try requireCurrent()
      }
      return .rejected(error, submitted: transport.hasSubmitted)
    }
  }
}
