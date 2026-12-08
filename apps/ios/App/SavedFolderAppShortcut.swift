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
  }
}

/// A list request delivered synchronously to an admitted scene.
@MainActor
final class SavedShortcutRequest {
  static let requests = PassthroughSubject<SavedShortcutRequest, Never>()
  private var claimed = false

  private init() {}

  static func deliver() {
    requests.send(SavedShortcutRequest())
  }

  func claim() -> Bool {
    guard !claimed else { return false }
    claimed = true
    return true
  }
}
