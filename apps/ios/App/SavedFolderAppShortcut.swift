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
    SavedShortcutRequest.deliver()
    return .result()
  }
}

/// A configurable action in Shortcuts. The widget's separate target shares
/// only generic navigation actions.
struct OpenSavedItemIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Saved Item"
  static let description = IntentDescription("Open a file or folder using its Raiun shortcut code.")

  @Parameter(title: "Saved item code")
  var code: String

  @available(*, deprecated)
  static var openAppWhenRun: Bool { true }
  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
  #endif
  static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

  @MainActor
  func perform() async throws -> some IntentResult {
    try SavedShortcutRequest.deliverItem(code: code)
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
    AppShortcut(
      intent: RaiunQuickNoteIntent(), phrases: ["Start a quick note in \(.applicationName)"],
      shortTitle: "Quick note", systemImageName: "square.and.pencil")
    AppShortcut(
      intent: RaiunScanInboxIntent(), phrases: ["Scan to Inbox with \(.applicationName)"],
      shortTitle: "Scan to Inbox", systemImageName: "doc.viewfinder")
    AppShortcut(
      intent: RaiunSearchIntent(), phrases: ["Search in \(.applicationName)"],
      shortTitle: "Search", systemImageName: "magnifyingglass")
    AppShortcut(
      intent: RaiunDraftsIntent(), phrases: ["Open drafts in \(.applicationName)"],
      shortTitle: "Drafts", systemImageName: "doc.badge.clock")
    AppShortcut(
      intent: RaiunTransfersIntent(), phrases: ["View transfers in \(.applicationName)"],
      shortTitle: "Transfers", systemImageName: "arrow.up.arrow.down")
  }
}

/// One short-lived navigation request can wait for launch or authentication.
/// A saved-item route carries only the opaque Keychain shelf record UUID.
@MainActor
final class SavedShortcutRequest {
  enum Route: Equatable {
    case savedItems, home, recents, offline, newItem
    case quickNote, scanInbox, search, drafts, transfers
    case savedItem(UUID)
  }
  let route: Route
  static let requests = PassthroughSubject<SavedShortcutRequest, Never>()
  private static var waiting: SavedShortcutRequest?
  private let expires: ContinuousClock.Instant
  private init(route: Route, now: ContinuousClock.Instant) {
    self.route = route
    expires = now.advanced(by: .seconds(20))
  }

  static func deliver(_ route: Route = .savedItems, now: ContinuousClock.Instant = .now) {
    let request = SavedShortcutRequest(route: route, now: now)
    waiting = request
    requests.send(request)
  }

  static func deliverItem(code: String, now: ContinuousClock.Instant = .now) throws {
    try Task.checkCancellation()
    guard code.utf8.count == 36, let id = UUID(uuidString: code),
      code.lowercased().utf8.elementsEqual(id.uuidString.lowercased().utf8)
    else { throw SavedShortcutCodeError.invalid }
    deliver(.savedItem(id), now: now)
  }

  static func pending(now: ContinuousClock.Instant = .now) -> SavedShortcutRequest? {
    guard let waiting, now < waiting.expires else {
      cancel()
      return nil
    }
    return waiting
  }

  static func iconRoute(_ type: String) -> Route? {
    switch type {
    case "quickNote": .quickNote
    case "scanInbox": .scanInbox
    case "drafts": .drafts
    case "search": .search
    default: nil
    }
  }

  static func cancel() { waiting = nil }

  func claim(now: ContinuousClock.Instant = .now) -> Bool {
    guard Self.pending(now: now) === self else { return false }
    Self.cancel()
    return true
  }
}

enum SavedShortcutCodeError: Error, Equatable, LocalizedError {
  case invalid

  var errorDescription: String? {
    String(localized: "Copy the shortcut code from Saved Items in Raiun.")
  }
}

/// A scene must be idle to start navigation. Its own Saved Items sheet or preview
/// can keep using the admission it captured before presentation.
struct SavedShortcutPresentation {
  let epoch: UUID
  let hasPresentation: Bool

  var idleEpoch: UUID? { hasPresentation ? nil : epoch }

  func owns(_ expected: UUID) -> Bool { epoch == expected }
}
