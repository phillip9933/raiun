import XCTest

@testable import Raiun

final class CompactTabOrderTests: XCTestCase {
  func testDefaultAndCorruptStorageKeepAllDestinationsReachable() {
    XCTAssertEqual(
      CompactTabOrder.destinations(from: CompactTabOrder.defaultValue),
      [.files, .offline, .transfers, .settings])
    for stored in ["", "unknown", "{malformed}", ",,,"] {
      XCTAssertEqual(CompactTabOrder.destinations(from: stored), CompactTabDestination.allCases)
    }
  }

  func testUnknownAndDuplicateIdentifiersAreRemovedAndMissingDefaultsAppended() {
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "settings,unknown,settings,transfers"),
      [.settings, .transfers, .files, .offline])
  }

  func testSavedOrderRoundTripsWithoutUsingPositionsAsIdentity() {
    let order: [CompactTabDestination] = [.settings, .offline, .files, .transfers]
    XCTAssertEqual(CompactTabOrder.destinations(from: CompactTabOrder.encode(order)), order)
    XCTAssertEqual(CompactTabOrder.encode(order), "settings,offline,files,transfers")
  }

  func testMovingRetainsEveryDestinationAndDoesNotMutateDraftInput() {
    let original = CompactTabDestination.allCases
    let moved = CompactTabOrder.moving(.settings, by: -1, in: original)
    XCTAssertEqual(moved, [.files, .offline, .settings, .transfers])
    XCTAssertEqual(CompactTabOrder.moving(.settings, by: 1, in: moved), original)
    XCTAssertEqual(original, [.files, .offline, .transfers, .settings])
    XCTAssertEqual(CompactTabOrder.moving(.files, by: -1, in: original), original)
    XCTAssertEqual(CompactTabOrder.moving(.settings, by: 1, in: original), original)
    XCTAssertEqual(CompactTabOrder.moving(.files, by: 2, in: original), original)
  }
}
