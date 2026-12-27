import AppIntents
import Combine
import XCTest

@testable import Raiun

final class LauncherActionTests: XCTestCase {
  @MainActor
  func testForegroundWidgetCommandsRouteInTheHostWithoutWriting() async throws {
    var observed: [SavedShortcutRequest.Route] = []
    let subscription = SavedShortcutRequest.requests.sink { observed.append($0.route) }
    defer {
      subscription.cancel()
      SavedShortcutRequest.cancel()
    }
    _ = try await RaiunQuickNoteIntent().perform()
    _ = try await RaiunScanInboxIntent().perform()
    _ = try await RaiunSearchIntent().perform()
    _ = try await RaiunDraftsIntent().perform()
    _ = try await RaiunTransfersIntent().perform()
    _ = try await RaiunHomeIntent().perform()
    _ = try await RaiunOfflineIntent().perform()
    _ = try await RaiunNewIntent().perform()
    _ = try await RaiunRecentsIntent().perform()
    XCTAssertEqual(
      observed,
      [
        .quickNote, .scanInbox, .search, .drafts, .transfers, .home, .offline, .newItem, .recents,
      ])
  }
}
