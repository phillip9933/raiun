import Combine
import Foundation
import RaiunCore

enum AccountRecentsError: LocalizedError, Equatable {
  case unavailable, sampleAccount
  var errorDescription: String? {
    switch self {
    case .unavailable: "This account or folder changed. Close Recents and open it again."
    case .sampleAccount: "These are sample files. Recents needs a connected account."
    }
  }
}

@MainActor
final class RecentsModel: ObservableObject {
  @Published private(set) var entries: [RecentFileLocator] = []
  @Published private(set) var loaded = false
  @Published private(set) var busy = false
  @Published private var loadFailure: (message: String, canRetry: Bool)?
  var failure: String? { loadFailure?.message }
  var canRetryFailure: Bool { loadFailure?.canRetry == true }
  private(set) var account: SavedAccount?
  private var epoch = UUID()
  private var tasks: [UUID: Task<Bool, Never>] = [:]
  private var tail: Task<Bool, Never>?
  private var tailID: UUID?
  private var drains = 0
  var disk: RecentsDisk?

  #if DEBUG
    // DEV-LIMIT(IOS-011): Native tests supply isolated storage and hydration only.
    private var testFixture: (services: RecentsServices, sampleAccount: SavedAccount?)?

    func installTestServices(_ services: RecentsServices, sampleAccount: SavedAccount? = nil) {
      testFixture = (services, sampleAccount)
    }

    func testServices(for account: SavedAccount, sampleMode: Bool) -> RecentsServices? {
      guard let testFixture else { return nil }
      if let sample = testFixture.sampleAccount {
        guard sampleMode, sample == account, sample.id.utf8.elementsEqual(account.id.utf8),
          sample.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
        else { return nil }
      } else if sampleMode {
        return nil
      }
      return testFixture.services
    }
  #endif

  func contains(_ locator: RecentFileLocator) -> Bool { entries.contains(locator) }
  var admissionTicket: UUID { epoch }

  func isCurrent(_ ticket: UUID, account: SavedAccount) -> Bool {
    epoch == ticket && self.account == account
      && self.account?.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
        == true
  }

  func publish(_ entries: [RecentFileLocator]) {
    self.entries = entries
    loaded = true
  }

  /// Invalidate admission before cancelling; retain every job until it finishes.
  /// A cancelled newest job may still be waiting for an older disk operation.
  func invalidate() {
    epoch = UUID()
    for task in tasks.values { task.cancel() }
    account = nil
    entries = []
    loaded = false
    busy = false
    loadFailure = nil
  }

  func drain() async {
    drains += 1
    defer { drains -= 1 }
    invalidate()
    let pending = Array(tasks.values)
    for task in pending { _ = await task.value }
  }

  /// FIFO jobs preserve an already admitted preview record when a view loads.
  /// Cancelling a caller cancels just its job, never loses older drain handles.
  func run(
    account: SavedAccount, current: @escaping @MainActor () -> Bool,
    operation: @escaping @MainActor (UUID) async throws -> Bool
  ) async -> Bool {
    guard !Task.isCancelled, current() else { return false }
    guard let task = enqueue(account: account, current: current, operation: operation) else {
      return false
    }
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Accepted UIKit receipts register synchronously, before dismissal or an
  /// account transition can interleave with task creation.
  func enqueue(
    account: SavedAccount, current: @escaping @MainActor () -> Bool,
    operation: @escaping @MainActor (UUID) async throws -> Bool
  ) -> Task<Bool, Never>? {
    guard drains == 0, current() else { return nil }
    if let existing = self.account,
      existing != account
        || !existing.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    {
      invalidate()
    }
    self.account = account
    let ticket = epoch
    let id = UUID()
    let previous = tail
    busy = true
    loadFailure = nil
    let task = Task { @MainActor in
      defer {
        self.tasks.removeValue(forKey: id)
        if self.tailID == id {
          self.tail = nil
          self.tailID = nil
        }
        self.busy = self.account != nil && !self.tasks.isEmpty
      }
      _ = await previous?.value
      guard !Task.isCancelled, self.isCurrent(ticket, account: account), current() else {
        return false
      }
      do { return try await operation(ticket) } catch is CancellationError { return false } catch {
        guard !Task.isCancelled, self.isCurrent(ticket, account: account), current() else {
          return false
        }
        self.loaded = false
        self.loadFailure = (
          Self.message(error), (error as? AccountRecentsError) != .sampleAccount
        )
        return false
      }
    }
    tasks[id] = task
    tail = task
    tailID = id
    return task
  }

  static func message(_ error: Error) -> String {
    if let error = error as? AccountRecentsError { return error.localizedDescription }
    if let error = error as? RecentFilesStoreError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    if error is SearchHydrationError {
      return "This file’s location changed. Browse to it from its Space."
    }
    if error is LocalStorageError { return "Unlock your device to open Recents." }
    if let error = error as? OAuthSessionError { return error.localizedDescription }
    return "Recents could not be opened or updated. Unlock your device and try again."
  }
}
