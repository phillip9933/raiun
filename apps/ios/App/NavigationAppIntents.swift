import AppIntents
import Foundation

// Foreground intents run in Raiun’s app process. The extension shares the intent types
// for widget configuration only. Never add an account store or write handoff there.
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
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.home)
    #endif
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
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.recents)
    #endif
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
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.offline)
    #endif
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
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.newItem)
    #endif
    return .result()
  }
}

struct RaiunQuickNoteIntent: AppIntent {
  static let title: LocalizedStringResource = "Quick note"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.quickNote)
    #endif
    return .result()
  }
}

struct RaiunScanInboxIntent: AppIntent {
  static let title: LocalizedStringResource = "Scan to Inbox"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.scanInbox)
    #endif
    return .result()
  }
}

struct RaiunSearchIntent: AppIntent {
  static let title: LocalizedStringResource = "Search"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.search)
    #endif
    return .result()
  }
}

struct RaiunDraftsIntent: AppIntent {
  static let title: LocalizedStringResource = "Drafts"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.drafts)
    #endif
    return .result()
  }
}

struct RaiunTransfersIntent: AppIntent {
  static let title: LocalizedStringResource = "Transfers"
  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    #if !RAIUN_WIDGET
      SavedShortcutRequest.deliver(.transfers)
    #endif
    return .result()
  }
}
