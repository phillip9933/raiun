import UIKit

/// The long-press menu carries only fixed actions. SwiftUI still owns the
/// window, the OAuth callback, authentication and destination admission.
@MainActor
final class LauncherDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    application.shortcutItems = [
      UIApplicationShortcutItem(
        type: "quickNote", localizedTitle: String(localized: "Quick note"),
        localizedSubtitle: nil, icon: .init(systemImageName: "square.and.pencil")),
      UIApplicationShortcutItem(
        type: "scanInbox", localizedTitle: String(localized: "Scan to Inbox"),
        localizedSubtitle: nil, icon: .init(systemImageName: "doc.viewfinder")),
      UIApplicationShortcutItem(
        type: "search", localizedTitle: String(localized: "Search"),
        localizedSubtitle: nil, icon: .init(systemImageName: "magnifyingglass")),
      UIApplicationShortcutItem(
        type: "drafts", localizedTitle: String(localized: "Drafts"),
        localizedSubtitle: nil, icon: .init(systemImageName: "doc.badge.clock")),
    ]
    return true
  }

  func application(
    _ application: UIApplication, configurationForConnecting session: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
    if session.role == .windowApplication {
      configuration.delegateClass = LauncherSceneDelegate.self
    }
    return configuration
  }
}

@MainActor
final class LauncherSceneDelegate: NSObject, UIWindowSceneDelegate {
  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
  ) {
    if let item = options.shortcutItem { _ = send(item) }
  }

  func windowScene(
    _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
    completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(send(shortcutItem))
  }

  private func send(_ item: UIApplicationShortcutItem) -> Bool {
    guard let route = SavedShortcutRequest.iconRoute(item.type) else { return false }
    SavedShortcutRequest.deliver(route)
    return true
  }
}
