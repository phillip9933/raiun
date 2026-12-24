import BackgroundTasks
import Foundation
import UIKit

/// Background App Refresh schedules source checks. Delivery and expiry belong to iOS.
@MainActor
enum BackupCheckBackgroundRuntime {
  nonisolated static let identifier = "app.raiun.ios.backup-check"

  static var protectedDataAvailable: Bool { UIApplication.shared.isProtectedDataAvailable }

  static var canRefresh: Bool { UIApplication.shared.backgroundRefreshStatus == .available }

  static var isBackgroundAndProtected: Bool {
    UIApplication.shared.applicationState == .background && protectedDataAvailable && canRefresh
  }

  static func submit(due: Date, identifier: String = BackupCheckBackgroundRuntime.identifier) throws
  {
    let request = BGAppRefreshTaskRequest(identifier: identifier)
    request.earliestBeginDate = max(due, Date.now.addingTimeInterval(60))
    try BGTaskScheduler.shared.submit(request)
  }

  static func cancel(identifier: String = BackupCheckBackgroundRuntime.identifier) {
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
  }
}
