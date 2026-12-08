import Combine
import XCTest

@testable import Raiun

final class SavedFolderShortcutRequestTests: XCTestCase {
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
