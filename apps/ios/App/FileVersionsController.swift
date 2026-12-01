import Combine
import Foundation
import RaiunCore

/// One captured file owns transient metadata, not an atomic ETag history snapshot.
@MainActor
final class FileVersionsController: ObservableObject {
  enum Phase: Equatable { case idle, loading, loaded, cancelled, failed, unavailable }
  @Published private(set) var phase: Phase = .idle
  @Published private(set) var listing: FileVersionListing?
  @Published private(set) var failure: String?
  private var task: Task<Void, Never>?
  private var observation: AnyCancellable?
  private var epoch = UUID()

  @discardableResult
  func load(using services: FileVersionsServices) -> Task<Void, Never>? {
    guard phase != .loading else { return nil }
    guard services.current(), !Task.isCancelled else {
      invalidate()
      return nil
    }
    observation?.cancel()
    observation = services.invalidations.sink { [weak self] _ in self?.invalidate() }
    let ticket = UUID()
    epoch = ticket
    listing = nil
    failure = nil
    phase = .loading
    let work = Task { [weak self] in
      do {
        try Task.checkCancellation()
        guard services.current() else {
          if let self, self.epoch == ticket { self.invalidate() }
          return
        }
        let result = try await services.list()
        try Task.checkCancellation()
        guard let self, self.epoch == ticket else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        guard services.context.accepts(result) else { throw CloudError.invalidResponse }
        self.listing = result
        self.phase = .loaded
      } catch {
        guard let self, self.epoch == ticket else { return }
        guard services.current() else {
          self.invalidate()
          return
        }
        self.listing = nil
        if error is CancellationError || Task.isCancelled {
          self.phase = .cancelled
        } else {
          self.failure = Self.message(error)
          self.phase = .failed
        }
      }
      guard let self, self.epoch == ticket else { return }
      self.task = nil
    }
    task = work
    return work
  }

  func cancel() { clear(phase: .cancelled) }
  func invalidate() { clear(phase: .unavailable) }

  private func clear(phase: Phase) {
    epoch = UUID()
    task?.cancel()
    task = nil
    observation?.cancel()
    observation = nil
    listing = nil
    failure = nil
    self.phase = phase
  }

  private static func message(_ error: Error) -> String {
    if let error = error as? FileVersionsError { return error.localizedDescription }
    if let error = error as? AccountFileVersionsError { return error.localizedDescription }
    if let error = error as? CloudError {
      if error == .preconditionRequired {
        return "This file changed. Close Version history and open it again."
      }
      return error.localizedDescription
    }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    return "Version history could not be checked. Check your connection and account, then refresh."
  }
}
