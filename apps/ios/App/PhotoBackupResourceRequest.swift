import Foundation
import RaiunCore
import Synchronization

enum PhotoBackupResourceReadError: Error, Equatable, Sendable {
  case permissionChanged, originalUnavailable, sourceChanged, scopeChanged, timedOut, callbackOrder
}

enum PhotoBackupResourceRequest {
  typealias DataCallback = @Sendable (Data) -> Void
  typealias CompletionCallback = @Sendable (Bool) -> Void
  typealias Stop = @Sendable () -> Void

  /// The provider may call back before it returns a request ID. Keep cancellation outside
  /// its callbacks, and wait for any admitted write to leave the staging sink.
  static func run(
    current: @escaping @Sendable () -> Bool,
    timeout: Duration = .seconds(120),
    sink: @escaping @Sendable (Data) throws -> Void,
    start: (@escaping DataCallback, @escaping CompletionCallback) throws -> Stop
  ) async throws {
    let gate = Gate()
    let timer = Task {
      do {
        try await Task.sleep(for: timeout)
        gate.fail(PhotoBackupResourceReadError.timedOut)
      } catch {}
    }
    defer { timer.cancel() }
    var cancel: Stop?
    defer { if gate.shouldCancelProvider() { cancel?() } }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        guard gate.install(continuation) else { return }
        do {
          try Task.checkCancellation()
          guard current() else { throw PhotoBackupResourceReadError.scopeChanged }
          cancel = try start(
            { data in gate.receive(data, current: current, sink: sink) },
            { success in gate.complete(success: success) })
        } catch {
          if let readError = error as? PhotoBackupResourceReadError {
            gate.fail(readError)
          } else if error is CancellationError {
            gate.fail(CancellationError())
          } else {
            gate.fail(PhotoBackupResourceReadError.originalUnavailable)
          }
        }
      }
    } onCancel: {
      gate.fail(CancellationError())
    }
    try Task.checkCancellation()
    guard current() else { throw PhotoBackupResourceReadError.scopeChanged }
  }

  private final class Gate: Sendable {
    private struct State {
      var continuation: CheckedContinuation<Void, Error>?
      var outcome: Result<Void, Error>?
      var receiving = false
      var receivedBody = false
      var providerFinished = false

      mutating func takeCompletion() -> (CheckedContinuation<Void, Error>, Result<Void, Error>)? {
        guard !receiving, let continuation, let outcome else { return nil }
        self.continuation = nil
        return (continuation, outcome)
      }
    }

    private static let maximumSinkChunk = 64 * 1_024
    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
      let prior = state.withLock { state -> Result<Void, Error>? in
        if let outcome = state.outcome { return outcome }
        state.continuation = continuation
        return nil
      }
      if let prior { continuation.resume(with: prior) }
      return prior == nil
    }

    func receive(
      _ data: Data, current: @Sendable () -> Bool, sink: @Sendable (Data) throws -> Void
    ) {
      let admitted = state.withLock { state in
        guard state.outcome == nil else { return false }
        guard !state.receiving else {
          state.outcome = .failure(PhotoBackupResourceReadError.callbackOrder)
          return false
        }
        state.receiving = true
        return true
      }
      guard admitted else { return }
      defer {
        let completion = state.withLock { state in
          state.receiving = false
          return state.takeCompletion()
        }
        if let (continuation, result) = completion { continuation.resume(with: result) }
      }
      do {
        var offset = data.startIndex
        while offset < data.endIndex, state.withLock({ $0.outcome == nil }) {
          guard current() else { throw PhotoBackupResourceReadError.scopeChanged }
          let count = min(Self.maximumSinkChunk, data.endIndex - offset)
          let next = offset + count
          try sink(data[offset..<next])
          state.withLock { $0.receivedBody = true }
          offset = next
        }
      } catch {
        if let stagingError = error as? UploadStagingError {
          fail(stagingError)
        } else if let readError = error as? PhotoBackupResourceReadError {
          fail(readError)
        } else if error is CancellationError {
          fail(CancellationError())
        } else {
          fail(PhotoBackupResourceReadError.originalUnavailable)
        }
      }
    }

    func complete(success: Bool) {
      let completion = state.withLock { state in
        state.providerFinished = true
        if state.outcome == nil {
          if state.receiving {
            state.outcome = .failure(PhotoBackupResourceReadError.callbackOrder)
          } else if success && state.receivedBody {
            state.outcome = .success(())
          } else {
            state.outcome = .failure(PhotoBackupResourceReadError.originalUnavailable)
          }
        }
        return state.takeCompletion()
      }
      if let (continuation, result) = completion { continuation.resume(with: result) }
    }

    func fail(_ error: any Error) {
      let completion = state.withLock { state in
        if state.outcome == nil { state.outcome = .failure(error) }
        return state.takeCompletion()
      }
      if let (continuation, result) = completion { continuation.resume(with: result) }
    }

    func shouldCancelProvider() -> Bool {
      state.withLock {
        if case .failure? = $0.outcome { return !$0.providerFinished }
        return false
      }
    }
  }
}
