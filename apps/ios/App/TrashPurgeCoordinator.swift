import Combine
import CryptoKit
import Foundation
import RaiunCore

/// AppStore-owned task lifetime and reconciliation debt, independent of a presented sheet.
@MainActor
final class TrashPurgeCoordinator: ObservableObject {
  nonisolated static let maximumBatchItems = 20

  enum State: Equatable {
    case ready, running, confirmed, uncertain, stopped
    case restoring, restored, restoreUnconfirmed, restoreStopped
    case partial(confirmed: Int, selected: Int)

    var isRunning: Bool { self == .running || self == .restoring }

    var message: String? {
      switch self {
      case .ready: nil
      case .restoring: String(localized: "Restoring the file with a unique name…")
      case .restored: String(localized: "File restored. Refresh Deleted files to continue.")
      case .restoreUnconfirmed:
        String(
          localized:
            "Couldn’t verify the restore. Check the original folder and refresh Deleted files.")
      case .restoreStopped:
        String(localized: "Restore stopped. Refresh Deleted files before trying again.")
      case .running: "Permanent deletion is in progress. Closing this screen does not undo it."
      case .confirmed:
        "The server confirmed permanent deletion. Refresh Deleted files to check this Space."
      case .uncertain:
        "Permanent deletion could not be confirmed. Refresh Deleted files before deciding on a new action."
      case .partial(let confirmed, let selected):
        String(
          localized:
            "The server confirmed permanent deletion for \(confirmed) of \(selected) selected items. Refresh Deleted files before continuing."
        )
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
    let restoring: Bool
    var cancelled = false
    var actionStarted = false
    var confirmed = 0
    var task: Task<Void, Never>?
    var observation: AnyCancellable?
    init(_ context: TrashContext, restoring: Bool) {
      self.restoring = restoring
      contextID = context.id
      scope = Scope(context)
    }
  }

  @Published private(set) var revision = UUID()
  private var active: Attempt?
  private var debts: [Scope: Debt] = [:]

  func state(for context: TrashContext) -> State {
    if let active { return active.restoring ? .restoring : .running }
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
    context: TrashContext, selected: Int, restoring: Bool = false,
    current: @escaping @MainActor () -> Bool,
    invalidations: AnyPublisher<Void, Never>,
    operation: @escaping @MainActor (
      @escaping @MainActor @Sendable () -> Void, @MainActor () -> Void
    ) async throws ->
      Void
  ) throws -> Task<Void, Never> {
    try Task.checkCancellation()
    guard current() else { throw AccountTrashError.unavailable }
    guard active == nil else { throw AccountTrashPurgeError.busy }
    guard debts[Scope(context)] == nil else {
      throw AccountTrashPurgeError.refreshRequired
    }
    guard debts.count < 32 else { throw AccountTrashPurgeError.reconciliationLimit }
    let attempt = Attempt(context, restoring: restoring)
    active = attempt
    debts[attempt.scope] = Debt(id: attempt.id, state: .stopped)
    attempt.observation = invalidations.sink { [weak self] _ in self?.cancel(attempt.id) }
    revision = UUID()
    let task = Task { [self] in
      var outcome: State = .stopped
      do {
        try Task.checkCancellation()
        guard !attempt.cancelled, current() else { throw AccountTrashError.unavailable }
        try await operation({ attempt.actionStarted = true }, { attempt.confirmed += 1 })
        try Task.checkCancellation()
        guard !attempt.cancelled, current() else { throw AccountTrashError.unavailable }
        outcome = restoring ? .restored : .confirmed
      } catch {
        if restoring {
          outcome = attempt.actionStarted ? .restoreUnconfirmed : .restoreStopped
        } else if attempt.confirmed > 0 && attempt.confirmed < selected {
          outcome = .partial(confirmed: attempt.confirmed, selected: selected)
        } else {
          outcome = attempt.actionStarted ? .uncertain : .stopped
        }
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
  case busy, refreshRequired, reconciliationLimit, invalidSelection
  var errorDescription: String? {
    switch self {
    case .invalidSelection:
      String(
        localized:
          "Select between 1 and \(TrashPurgeCoordinator.maximumBatchItems) deleted items, then confirm again."
      )
    case .busy: "A permanent deletion is still settling. Wait, then refresh Deleted files."
    case .refreshRequired: "Refresh Deleted files before choosing a new permanent deletion."
    case .reconciliationLimit:
      "Refresh Spaces with unresolved deletions before starting another permanent deletion."
    }
  }
}
