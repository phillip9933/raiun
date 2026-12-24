import Combine
import Foundation
import RaiunCore

extension AppStore {
  func captureBulkFilesCopyDestination(
    _ folder: URL, review: BulkFilesCopyReview, revision: UUID
  ) async throws -> OCNoteExport.OrdinaryDestination {
    guard review.activeRevision(in: self) == revision else { throw CancellationError() }
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      return try OCNoteExport.OrdinaryDestination(folder: folder)
    }
    let destination = try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
    try Task.checkCancellation()
    guard review.activeRevision(in: self) == revision else { throw CancellationError() }
    return destination
  }

  func saveBulkFilesCopies(
    _ review: BulkFilesCopyReview, to destination: OCNoteExport.OrdinaryDestination, revision: UUID,
    lease: BulkFilesCopyLease, report: (Int, BulkFilesCopyOutcome) -> Void
  ) async throws {
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try lease.requireCurrent()
      guard review.activeRevision(in: self) == revision else { throw CancellationError() }
    }
    try requireCurrent()
    try review.consume(in: self, revision: revision)
    let invalidate: @MainActor () -> Void = {
      if review.activeRevision(in: self) != revision { lease.revoke() }
    }
    let sceneObserver = appLock.objectWillChange.sink { _ in
      MainActor.assumeIsolated {
        invalidate()
      }
    }
    defer {
      sceneObserver.cancel()
      lease.revoke()
    }

    let account = makeClient(review.account).account
    let connection = browsingTransport(review.account, admission: review.admission) {
      try requireCurrent()
    }
    let credential = try await credential(review.account)
    let source = review.source
    await BulkFilesCopyRun.execute(
      review.targets.map(\.item), requireCurrent: requireCurrent,
      save: { item in
        do {
          let reader = connection.ordinaryCopyReader(
            account: account, item: item, space: source.space)
          let copy = try await self.network {
            try await reader.read(
              for: item, in: source.space, credential: credential, expectedParentID: source.itemID,
              requireCurrent: { try await requireCurrent() })
          }
          try requireCurrent()
          return try await self.networkMutation(
            {
              try await Self.publishBulkFilesCopy(
                copy, to: destination, lease: lease, requireCurrent: requireCurrent)
            }, onRetired: { _ in OCNoteExportError.publishUncertain })
        } catch {
          if error is CancellationError { throw error }
          return BulkFilesCopyOutcome.forExportFailure(error)
        }
      }, report: report)
  }

  private static func publishBulkFilesCopy(
    _ copy: OrdinaryFileCopy, to destination: OCNoteExport.OrdinaryDestination,
    lease: BulkFilesCopyLease, requireCurrent: @MainActor @Sendable () throws -> Void
  ) async throws -> BulkFilesCopyOutcome {
    try requireCurrent()
    let worker = Task.detached(priority: .userInitiated) {
      try destination.save(copy.bytes, name: copy.name, requireCurrent: lease.requireCurrent)
    }
    try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      lease.revoke()
      worker.cancel()
    }
    do { try requireCurrent() } catch { throw OCNoteExportError.publishUncertain }
    return .saved
  }
}
