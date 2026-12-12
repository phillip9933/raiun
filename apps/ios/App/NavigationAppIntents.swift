import AppIntents
import Foundation

// The system can display these actions before a scene is ready. No account,
// folder or file identifiers are part of the action or its parameters.
struct RaiunHomeIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Personal"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    SavedShortcutRequest.deliver(.home)
    return .result()
  }
}

struct RaiunRecentsIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Recents"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    SavedShortcutRequest.deliver(.recents)
    return .result()
  }
}

struct RaiunOfflineIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Offline"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    SavedShortcutRequest.deliver(.offline)
    return .result()
  }
}

struct RaiunNewIntent: AppIntent {
  static let title: LocalizedStringResource = "Open the Add menu"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    SavedShortcutRequest.deliver(.newItem)
    return .result()
  }
}
