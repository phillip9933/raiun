import Combine
import Foundation
import RaiunCore

/// Cancellation clears visible data immediately but retains the task until it actually settles.
@MainActor
final class GuestPermissionsController: ObservableObject {
  enum Phase: Equatable { case idle, loading, loaded, cancelled, failed, unavailable }
  private struct Snapshot {
    let epoch: UUID
    let phase: Phase
    var listing: GuestPermissionsListing? = nil
    var failure: String? = nil
    var mutationBoundary: UUID? = nil
  }
  @Published private var snapshot = Snapshot(epoch: UUID(), phase: .idle)
  // A reentrant notification must not overwrite the authoritative task/busy state.
  @Published private var activityRevision = UUID()
  private var task: Task<Void, Never>?
  private var running: UUID?
  private var epoch = UUID()
  private var invalidated = false
  private var cancellationRequested = false
  private var current: (@MainActor () -> Bool)?
  private var observation: AnyCancellable?

  var busy: Bool { task != nil }
  var phase: Phase { invalidated ? .unavailable : snapshot.phase }
  var listing: GuestPermissionsListing? {
    guard !invalidated, snapshot.epoch == epoch, current?() == true else { return nil }
    return snapshot.listing
  }
  var failure: String? {
    guard !invalidated, snapshot.epoch == epoch, current?() == true else { return nil }
    return snapshot.failure
  }
  var completedRead: GuestInventoryObservation? {
    guard phase == .loaded, let listing, let boundary = snapshot.mutationBoundary else {
      return nil
    }
    return GuestInventoryObservation(
      id: snapshot.epoch, mutationBoundary: boundary, listing: listing)
  }

  @discardableResult
  func load(using services: GuestPermissionsServices, mutationBoundary: UUID? = nil) -> Task<
    Void, Never
  >? {
    guard !invalidated, task == nil, services.canBegin(), !Task.isCancelled else { return nil }
    guard services.current() else {
      invalidate()
      return nil
    }
    let ticket = UUID()
    epoch = ticket
    running = ticket
    cancellationRequested = false
    current = services.current
    observation?.cancel()
    observation = services.invalidations.sink { [weak self] _ in self?.invalidate() }
    let work = Task { [weak self] in
      guard let self else { return }
      defer { self.finish(ticket) }
      guard self.accepts(ticket, services) else { return }
      guard services.canBegin() else {
        self.cancel()
        return
      }
      do {
        let result = try await services.list()
        guard self.accepts(ticket, services) else { return }
        guard services.context.accepts(result) else { throw CloudError.invalidResponse }
        self.snapshot = Snapshot(
          epoch: ticket, phase: .loaded, listing: result, mutationBoundary: mutationBoundary)
      } catch {
        guard self.accepts(ticket, services) else { return }
        self.snapshot = Snapshot(epoch: ticket, phase: .failed, failure: Self.message(error))
      }
    }
    task = work
    activityRevision = UUID()
    if accepts(ticket, services) { snapshot = Snapshot(epoch: ticket, phase: .loading) }
    return work
  }

  func cancel() {
    guard !invalidated, !cancellationRequested, task != nil || snapshot.phase != .idle else {
      return
    }
    cancellationRequested = true
    epoch = UUID()
    task?.cancel()
    snapshot = Snapshot(epoch: epoch, phase: .cancelled)
  }

  func invalidate() {
    guard !invalidated else { return }
    invalidated = true
    epoch = UUID()
    task?.cancel()
    observation?.cancel()
    observation = nil
    snapshot = Snapshot(epoch: epoch, phase: .unavailable)
  }

  func drain() async { await task?.value }

  private func accepts(_ ticket: UUID, _ services: GuestPermissionsServices) -> Bool {
    guard !invalidated, epoch == ticket, !Task.isCancelled else { return false }
    guard services.current() else {
      invalidate()
      return false
    }
    return true
  }

  private func finish(_ ticket: UUID) {
    guard running == ticket else { return }
    task = nil
    running = nil
    // The last publication can synchronously start another operation.
    activityRevision = UUID()
  }

  private static func message(_ error: Error) -> String {
    if error is CancellationError { return "The guest invitation check was cancelled." }
    if let error = error as? AccountGuestPermissionsError { return error.localizedDescription }
    if error is ItemSharingError {
      return "Guest invitations are unavailable or disabled on this server."
    }
    if let error = error as? CloudError {
      if error == .invalidResponse {
        return
          "Guest invitations could not be verified. Refresh or check them in the server’s web client."
      }
      return error.localizedDescription
    }
    if error is SearchHydrationError {
      return "This item changed. Close Sharing, refresh its folder and open it again."
    }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    return
      "Guest invitations could not be checked. Check your connection and account, then refresh."
  }
}
