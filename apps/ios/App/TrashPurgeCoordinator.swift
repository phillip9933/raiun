import Combine
import CryptoKit
import Foundation
import RaiunCore

/// AppStore-owned task lifetime and reconciliation debt, independent of a presented sheet.
@MainActor
final class TrashPurgeCoordinator: ObservableObject {
  enum State: Equatable {
    case ready, running, confirmed, uncertain, stopped

    var message: String? {
      switch self {
      case .ready: nil
      case .running: "Permanent deletion is in progress. Closing this screen does not undo it."
      case .confirmed:
        "The server confirmed permanent deletion. Refresh Deleted files to check this Space."
      case .uncertain:
        "Permanent deletion could not be confirmed. Refresh Deleted files before deciding on a new action."
      case .stopped: "Deletion was stopped. Refresh Deleted files before choosing an item again."
      }
    }
  }

  struct Scope: Hashable, Sendable {
    let digest: Data
    init(_ context: TrashContext) {
      let values = [
        context.session.account.id, context.session.account.server.absoluteString,
        context.space.id, context.space.rootItemID, context.space.davRoot.absoluteString,
      ]
      var hasher = SHA256()
      for value in values {
        let bytes = Data(value.utf8)
        hasher.update(data: Data("\(bytes.count):".utf8))
        hasher.update(data: bytes)
      }
      digest = Data(hasher.finalize())
    }
  }

  struct ReadTicket {
    let scope: Scope
    let debt: UUID?
  }

  private struct Debt {
    let id: UUID
    var state: State
  }
  @MainActor
  private final class Attempt {
    let id = UUID()
    let contextID: UUID
    let scope: Scope
    var cancelled = false
    var actionStarted = false
    var task: Task<Void, Never>?
    var observation: AnyCancellable?
    init(_ context: TrashContext) {
      contextID = context.id
      scope = Scope(context)
    }
  }

  @Published private(set) var revision = UUID()
  private var active: Attempt?
  private var debts: [Scope: Debt] = [:]

  func state(for context: TrashContext) -> State {
    if active != nil { return .running }
    return debts[Scope(context)]?.state ?? .ready
  }

  func beginRead(_ context: TrashContext) throws -> ReadTicket {
    guard active == nil else { throw AccountTrashPurgeError.busy }
    let scope = Scope(context)
    return ReadTicket(scope: scope, debt: debts[scope]?.id)
  }

  func finishRead(_ ticket: ReadTicket) throws {
    guard active == nil, debts[ticket.scope]?.id == ticket.debt else {
      throw AccountTrashPurgeError.refreshRequired
    }
    if debts.removeValue(forKey: ticket.scope) != nil { revision = UUID() }
  }

  @discardableResult
  func start(
    context: TrashContext, current: @escaping @MainActor () -> Bool,
    invalidations: AnyPublisher<Void, Never>,
    operation: @escaping @MainActor (@MainActor () -> Void) async throws -> Void
  ) throws -> Task<Void, Never> {
    try Task.checkCancellation()
    guard current() else { throw AccountTrashError.unavailable }
    guard active == nil else { throw AccountTrashPurgeError.busy }
    guard debts[Scope(context)] == nil else {
      throw AccountTrashPurgeError.refreshRequired
    }
    guard debts.count < 32 else { throw AccountTrashPurgeError.reconciliationLimit }
    let attempt = Attempt(context)
    active = attempt
    debts[attempt.scope] = Debt(id: attempt.id, state: .stopped)
    attempt.observation = invalidations.sink { [weak self] _ in self?.cancel(attempt.id) }
    revision = UUID()
    let task = Task { [self] in
      var outcome: State = .stopped
      do {
        try Task.checkCancellation()
        guard !attempt.cancelled, current() else { throw AccountTrashError.unavailable }
        try await operation { attempt.actionStarted = true }
        try Task.checkCancellation()
        guard !attempt.cancelled, current() else { throw AccountTrashError.unavailable }
        outcome = .confirmed
      } catch {
        outcome = attempt.actionStarted ? .uncertain : .stopped
      }
      // Only this actual task's terminal return releases admission. Cancellation alone cannot.
      guard active === attempt else { return }
      attempt.observation?.cancel()
      attempt.observation = nil
      attempt.task = nil
      active = nil
      debts[attempt.scope] = Debt(id: attempt.id, state: outcome)
      revision = UUID()
    }
    attempt.task = task
    if attempt.cancelled { task.cancel() }
    return task
  }

  func cancel(context: TrashContext) {
    guard let active, active.contextID == context.id else { return }
    cancel(active.id)
  }

  func cancelActive() {
    if let active { cancel(active.id) }
  }

  func drain() async { await active?.task?.value }

  private func cancel(_ id: UUID) {
    guard let active, active.id == id, !active.cancelled else { return }
    active.cancelled = true
    active.task?.cancel()
    revision = UUID()
  }
}

enum AccountTrashPurgeError: Error, LocalizedError {
  case busy, refreshRequired, reconciliationLimit
  var errorDescription: String? {
    switch self {
    case .busy: "A permanent deletion is still settling. Wait, then refresh Deleted files."
    case .refreshRequired: "Refresh Deleted files before choosing a new permanent deletion."
    case .reconciliationLimit:
      "Refresh Spaces with unresolved deletions before starting another permanent deletion."
    }
  }
}
