import Foundation

struct OrdinaryFileFavoriteBatchResult: Equatable, Sendable {
  enum Status: Equatable, Sendable { case completed, stopped, cancelled, refreshFailed }
  let requested: Int
  var acknowledged: Int
  var status: Status
}

/// Performs an already admitted selection sequentially. A failed/uncertain action is never retried.
@MainActor
enum OrdinaryFileFavoriteBatchRunner {
  struct Execution {
    let result: OrdinaryFileFavoriteBatchResult
    let failure: (any Error)?
  }

  static func run(
    count: Int, requireCurrent: () throws -> Void,
    perform: (Int) async throws -> Void, refresh: () async throws -> Void
  ) async -> Execution {
    var result = OrdinaryFileFavoriteBatchResult(
      requested: max(0, count), acknowledged: 0, status: .cancelled)
    guard count > 0 else { return Execution(result: result, failure: CancellationError()) }
    var refreshing = false
    do {
      for index in 0..<count {
        try Task.checkCancellation()
        try requireCurrent()
        try await perform(index)
        result.acknowledged += 1
        try Task.checkCancellation()
        try requireCurrent()
      }
      refreshing = true
      try await refresh()
      try Task.checkCancellation()
      try requireCurrent()
      result.status = .completed
      return Execution(result: result, failure: nil)
    } catch {
      if Task.isCancelled || error is CancellationError || (try? requireCurrent()) == nil {
        result.status = .cancelled
      } else {
        result.status = refreshing ? .refreshFailed : .stopped
      }
      return Execution(result: result, failure: error)
    }
  }
}
