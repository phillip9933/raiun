import Combine
import XCTest

@testable import Raiun

final class SavedFolderShortcutRequestTests: XCTestCase {
  @MainActor
  func testRequestIsNotReplayedToALaterSceneAndHasOnlyOneClaim() {
    SavedFolderShortcutRequest.deliver()

    var firstClaims: [Bool] = []
    let first = SavedFolderShortcutRequest.requests.sink { request in
      firstClaims.append(request.claim())
      firstClaims.append(request.claim())
    }
    XCTAssertTrue(firstClaims.isEmpty)

    SavedFolderShortcutRequest.deliver()
    XCTAssertEqual(firstClaims, [true, false])
    withExtendedLifetime(first) {}
  }
}
