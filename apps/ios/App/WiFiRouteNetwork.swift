import CoreLocation
import Foundation
import Network
import NetworkExtension
import UIKit

@MainActor
final class WiFiRouteNetwork {
  private lazy var location = CLLocationManager()
  private var monitor: NWPathMonitor?
  private var path: NWPath?
  private(set) var pathRevision = UUID()
  private var initialPathWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]

  enum SetupError: LocalizedError {
    case permissionRequested, permission, unavailable, differentNetwork
    case failedTest, pairedReadTestFailed, pairedWritesUnavailable

    var errorDescription: String? {
      if self == .pairedWritesUnavailable {
        return String(
          localized:
            "File changes are unavailable while both the local Wi-Fi address and the client certificate are enabled."
        )
      }
      return nil
    }
  }

  func observe() {
    guard monitor == nil else { return }
    let monitor = NWPathMonitor()
    self.monitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak monitor] next in
      Task { @MainActor in
        guard let self, let monitor, self.monitor === monitor else { return }
        self.path = next
        self.pathRevision = UUID()
        for waiter in self.initialPathWaiters.values { waiter.finish() }
      }
    }
    monitor.start(queue: DispatchQueue(label: "app.raiun.ios.wifi-selection"))
  }

  func stop() {
    monitor?.cancel()
    monitor = nil
    path = nil
    pathRevision = UUID()
    for waiter in initialPathWaiters.values { waiter.finish() }
  }

  /// Only the setup button can ask for permission. We never request location coordinates.
  func nameForSetup() async throws -> String {
    if location.authorizationStatus == .notDetermined {
      location.requestWhenInUseAuthorization()
      throw SetupError.permissionRequested
    }
    guard hasPermission else { throw SetupError.permission }
    await waitForInitialPath()
    try Task.checkCancellation()
    guard let name = await currentName() else { throw SetupError.unavailable }
    return name
  }

  private func waitForInitialPath() async {
    guard path == nil, monitor != nil else { return }
    let id = UUID()
    let (events, continuation) = AsyncStream<Void>.makeStream()
    initialPathWaiters[id] = continuation
    let deadline = Task {
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      continuation.finish()
    }
    defer {
      initialPathWaiters[id] = nil
      deadline.cancel()
      continuation.finish()
    }
    var iterator = events.makeAsyncIterator()
    _ = await iterator.next()
  }

  func currentName() async -> String? {
    guard UIApplication.shared.applicationState == .active,
      let path, Self.eligible(path), hasPermission
    else { return nil }
    let revision = pathRevision
    let name = await Self.fetchName()
    guard UIApplication.shared.applicationState == .active,
      pathRevision == revision, hasPermission
    else { return nil }
    return name
  }

  private static func fetchName() async -> String? {
    let (results, continuation) = AsyncStream<String?>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    NEHotspotNetwork.fetchCurrent {
      continuation.yield($0?.ssid)
      continuation.finish()
    }
    let deadline = Task {
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      continuation.finish()
    }
    defer {
      deadline.cancel()
      continuation.finish()
    }
    for await result in results { return result }
    return nil
  }

  private var hasPermission: Bool {
    [.authorizedWhenInUse, .authorizedAlways].contains(location.authorizationStatus)
      && location.accuracyAuthorization == .fullAccuracy
  }

  private static func eligible(_ path: NWPath) -> Bool {
    path.status == .satisfied && path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.other)
  }
}
