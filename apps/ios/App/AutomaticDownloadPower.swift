import Foundation
import UIKit

/// Monitoring belongs only to a charging-restricted automatic pass. When
/// power is unknown, wait for another pass without inspecting either folder.
@MainActor
final class AutomaticDownloadPower: DownloadPowerSource {
  private let device = UIDevice.current
  private var observer: NSObjectProtocol?
  private var enabledHere = false

  var connected: Bool {
    switch device.batteryState {
    case .charging, .full: true
    default: false
    }
  }

  func begin(onLoss: @escaping @MainActor @Sendable () -> Void) {
    enabledHere = !device.isBatteryMonitoringEnabled
    if enabledHere { device.isBatteryMonitoringEnabled = true }
    observer = NotificationCenter.default.addObserver(
      forName: UIDevice.batteryStateDidChangeNotification, object: device, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.observer != nil, !self.connected else { return }
        onLoss()
      }
    }
  }

  func end() {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    if enabledHere { device.isBatteryMonitoringEnabled = false }
    enabledHere = false
  }
}
