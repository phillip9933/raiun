import Foundation
import UIKit

/// One UIKit assertion covers admitted manual PUTs and accepted ordinary GETs.
/// It owns cancellation only, never admission or durable resumption.
@MainActor
final class ActiveTransferContinuation {
  typealias Expiration = @MainActor @Sendable () -> Void

  @MainActor
  struct Driver {
    let begin: @MainActor (@escaping Expiration) -> UIBackgroundTaskIdentifier
    let end: @MainActor (UIBackgroundTaskIdentifier) -> Void

    static let application = Driver(
      begin: { expiration in
        UIApplication.shared.beginBackgroundTask(withName: "File transfer") {
          // UIKit calls expiration synchronously on the main thread.
          MainActor.assumeIsolated { expiration() }
        }
      },
      end: { UIApplication.shared.endBackgroundTask($0) })
  }

  private let driver: Driver
  private var generation: UUID?
  private var assertion: UIBackgroundTaskIdentifier = .invalid
  private var cancellations: [String: @MainActor () -> Void] = [:]

  init(driver: Driver = .application) {
    self.driver = driver
  }

  func begin(_ transfer: String, cancel: @escaping @MainActor () -> Void) throws {
    try Task.checkCancellation()
    cancellations[transfer] = cancel
    guard generation == nil else { return }
    let generation = UUID()
    self.generation = generation
    let identifier = driver.begin { [weak self] in self?.expire(generation) }
    // Also handles synchronous refusal from a driver.
    guard self.generation == generation else {
      if identifier != .invalid { driver.end(identifier) }
      throw CancellationError()
    }
    assertion = identifier
    if identifier == .invalid { endAll() }
  }

  func holdsAssertion(for transfer: String) -> Bool {
    assertion != .invalid && cancellations[transfer] != nil
  }

  func end(_ transfer: String) {
    guard cancellations.removeValue(forKey: transfer) != nil, cancellations.isEmpty else { return }
    endAll()
  }

  func endAll() {
    let identifier = assertion
    assertion = .invalid
    generation = nil
    cancellations.removeAll()
    if identifier != .invalid { driver.end(identifier) }
  }

  private func expire(_ generation: UUID) {
    guard self.generation == generation else { return }
    let stopped = Array(cancellations.values)
    for cancel in stopped { cancel() }
    endAll()
  }
}
