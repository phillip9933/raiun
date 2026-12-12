import AppIntents
import Combine
import Foundation

struct OpenSavedFoldersIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Saved Items"
  static let description = IntentDescription("Open the Saved Items list in Raiun.")
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    // DEV-LIMIT(IOS-019): A scene that is not ready needs a new user action.
    SavedShortcutRequest.deliver()
    return .result()
  }
}

struct RaiunAppShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: OpenSavedFoldersIntent(),
      phrases: [
        "Open saved items in \(.applicationName)", "Open saved folders in \(.applicationName)",
      ],
      shortTitle: "Saved Items",
      systemImageName: "bookmark")
    AppShortcut(
      intent: RaiunHomeIntent(), phrases: ["Open Personal in \(.applicationName)"],
      shortTitle: "Personal", systemImageName: "folder")
    AppShortcut(
      intent: RaiunRecentsIntent(), phrases: ["Open Recents in \(.applicationName)"],
      shortTitle: "Recents", systemImageName: "clock")
    AppShortcut(
      intent: RaiunOfflineIntent(), phrases: ["Open Offline in \(.applicationName)"],
      shortTitle: "Offline", systemImageName: "arrow.down.circle")
    AppShortcut(
      intent: RaiunNewIntent(), phrases: ["Start a new item in \(.applicationName)"],
      shortTitle: "New", systemImageName: "plus.circle")
  }
}

/// A shortcut is delivered synchronously, with no replay to future scenes.
@MainActor
final class SavedShortcutRequest {
  enum Route: Equatable { case savedItems, home, recents, offline, newItem }
  let route: Route
  static let requests = PassthroughSubject<SavedShortcutRequest, Never>()
  private var claimed = false

  private init(route: Route) { self.route = route }

  static func deliver(_ route: Route = .savedItems) {
    requests.send(SavedShortcutRequest(route: route))
  }

  func claim() -> Bool {
    guard !claimed else { return false }
    claimed = true
    return true
  }
}
