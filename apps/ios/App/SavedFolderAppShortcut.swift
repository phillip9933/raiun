import AppIntents
import Combine
import Foundation

struct OpenSavedFoldersIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Saved Folders"
  static let description = IntentDescription("Open the saved folder prompt in Raiun.")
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
    SavedFolderShortcutRequest.deliver()
    return .result()
  }
}

struct RaiunAppShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: OpenSavedFoldersIntent(),
      phrases: ["Open saved folders in \(\.applicationName)"],
      shortTitle: "Saved Folders",
      systemImageName: "folder")
  }
}

/// A prompt signal, delivered synchronously. No request waits for unlock or account restoration.
@MainActor
final class SavedFolderShortcutRequest {
  static let requests = PassthroughSubject<SavedFolderShortcutRequest, Never>()
  private var claimed = false

  private init() {}

  static func deliver() {
    requests.send(SavedFolderShortcutRequest())
  }

  func claim() -> Bool {
    guard !claimed else { return false }
    claimed = true
    return true
  }
}
