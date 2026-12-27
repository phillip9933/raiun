import Combine
import XCTest

@testable import Raiun

final class SavedFolderShortcutRequestTests: XCTestCase {
  @MainActor
  func testNavigationRoutesAreDistinctAndConsumedOnlyOnce() {
    let routes: [SavedShortcutRequest.Route] = [
      .home, .recents, .offline, .newItem, .quickNote, .scanInbox, .search, .drafts, .transfers,
    ]
    var observed: [SavedShortcutRequest.Route] = []
    let subscription = SavedShortcutRequest.requests.sink { request in
      XCTAssertTrue(request.claim())
      observed.append(request.route)
      XCTAssertFalse(request.claim())
    }
    withExtendedLifetime(subscription) {
      for route in routes { SavedShortcutRequest.deliver(route) }
      SavedShortcutRequest.deliver()
    }
    XCTAssertEqual(observed, routes + [.savedItems])
  }

  @MainActor
  func testRequestIsNotReplayedToALaterSceneAndHasOnlyOneClaim() {
    SavedShortcutRequest.deliver()

    var firstClaims: [Bool] = []
    let first = SavedShortcutRequest.requests.sink { request in
      firstClaims.append(request.claim())
      firstClaims.append(request.claim())
    }
    XCTAssertTrue(firstClaims.isEmpty)

    SavedShortcutRequest.deliver()
    XCTAssertEqual(firstClaims, [true, false])
    withExtendedLifetime(first) {}
  }

  @MainActor
  func testIconRoutesCannotSupplyContentOrWriteCommands() {
    XCTAssertEqual(SavedShortcutRequest.iconRoute("quickNote"), .quickNote)
    XCTAssertEqual(SavedShortcutRequest.iconRoute("scanInbox"), .scanInbox)
    XCTAssertEqual(SavedShortcutRequest.iconRoute("search"), .search)
    XCTAssertEqual(SavedShortcutRequest.iconRoute("drafts"), .drafts)
    XCTAssertNil(SavedShortcutRequest.iconRoute("quickNote?title=secret"))
    XCTAssertNil(SavedShortcutRequest.iconRoute("upload"))
  }

  @MainActor
  func testStartupHandoffExpiresAndCannotBeReplayedOrReplacedByAnOldScene() throws {
    let now = ContinuousClock.now
    SavedShortcutRequest.deliver(.search, now: now)
    let old = try XCTUnwrap(SavedShortcutRequest.pending(now: now))
    SavedShortcutRequest.deliver(.quickNote, now: now)
    XCTAssertFalse(old.claim(now: now))
    let current = try XCTUnwrap(SavedShortcutRequest.pending(now: now))
    XCTAssertEqual(current.route, .quickNote)
    XCTAssertTrue(current.claim(now: now.advanced(by: .seconds(19))))
    XCTAssertFalse(current.claim(now: now))
    SavedShortcutRequest.deliver(.drafts, now: now)
    XCTAssertNil(SavedShortcutRequest.pending(now: now.advanced(by: .seconds(20))))
    SavedShortcutRequest.deliver(.scanInbox, now: now)
    SavedShortcutRequest.cancel()
    XCTAssertNil(SavedShortcutRequest.pending(now: now))
  }
}
