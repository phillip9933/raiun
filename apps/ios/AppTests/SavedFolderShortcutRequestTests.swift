import Combine
import XCTest

@testable import Raiun

final class SavedFolderShortcutRequestTests: XCTestCase {
  @MainActor
  func testNavigationRoutesAreDistinctAndConsumedOnlyOnce() {
    let routes: [SavedShortcutRequest.Route] = [.home, .recents, .offline, .newItem]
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
}
