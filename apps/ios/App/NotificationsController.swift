import Combine
import Foundation
import RaiunCore

@MainActor
final class NotificationsController: @preconcurrency ObservableObject {
  enum Phase: Equatable { case idle, loading, loaded, cancelled, failed, unavailable }
  let objectWillChange = ObservableObjectPublisher()
  private(set) var phase: Phase = .idle
  private(set) var records: [ServerNotification] = []
  private(set) var failure: String?
  private(set) var sceneIsActive = false
  private var epoch = UUID()
  private var task: Task<Void, Never>?
  private var observation: AnyCancellable?

  func enterActiveScene() {
    guard phase != .unavailable else { return }
    sceneIsActive = true
  }

  @discardableResult
  func load(
    using services: NotificationsServices,
    onLoaded: (@MainActor ([ServerNotification]) -> Void)? = nil
  ) -> Task<Void, Never>? {
    guard phase != .loading, phase != .unavailable else { return nil }
    guard sceneIsActive, services.current(), !Task.isCancelled else {
      invalidate()
      return nil
    }
    observation?.cancel()
    observation = services.invalidations.sink { [weak self] _ in self?.invalidate() }
    let ticket = UUID()
    epoch = ticket
    publish(.loading)
    // A synchronous observer can close the sheet during loading publication.
    guard epoch == ticket else { return nil }
    guard sceneIsActive, services.current() else {
      invalidate()
      return nil
    }
    let work = Task { [weak self] in
      do {
        try Task.checkCancellation()
        guard let self, self.epoch == ticket else { return }
        guard self.sceneIsActive, services.current() else {
          self.invalidate()
          return
        }
        let rows = try await services.list()
        try Task.checkCancellation()
        guard self.epoch == ticket, self.sceneIsActive else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        self.publish(.loaded, records: rows)
        guard self.epoch == ticket, self.sceneIsActive, services.current() else { return }
        onLoaded?(rows)
      } catch {
        guard let self, self.epoch == ticket, self.sceneIsActive else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        if error is CancellationError || Task.isCancelled {
          self.publish(.cancelled)
        } else {
          self.publish(.failed, failure: Self.message(error))
        }
      }
      guard let self, self.epoch == ticket else { return }
      self.task = nil
    }
    task = work
    return work
  }

  func openingFailed(_ error: Error) {
    guard sceneIsActive, phase != .unavailable else { return }
    publish(.failed, failure: Self.message(error))
  }

  func cancel() {
    guard phase != .unavailable else { return }
    clear(.cancelled)
  }

  func invalidate() {
    sceneIsActive = false
    clear(.unavailable)
  }

  private func clear(_ phase: Phase) {
    epoch = UUID()
    task?.cancel()
    task = nil
    observation?.cancel()
    observation = nil
    publish(phase)
  }

  private func publish(
    _ phase: Phase, records: [ServerNotification] = [], failure: String? = nil
  ) {
    self.phase = phase
    self.records = records
    self.failure = failure
    // Notify after the full state change so reentrant invalidation cannot restore old records.
    objectWillChange.send()
  }

  private static func message(_ error: Error) -> String {
    if let account = error as? AccountNotificationsError { return account.localizedDescription }
    if let server = error as? ServerNotificationsError { return server.localizedDescription }
    if let cloud = error as? CloudError { return cloud.localizedDescription }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    return "Notifications could not be checked. Check your connection and account, then refresh."
  }
}
