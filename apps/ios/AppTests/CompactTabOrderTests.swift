import XCTest

@testable import Raiun

final class CompactTabOrderTests: XCTestCase {
  func testHomeIsOptionalAndDoesNotDisplaceAnExistingPin() {
    XCTAssertFalse(CompactTabOrder.defaults.contains(.home))
    XCTAssertEqual(
      CompactTabOrder.toggling(.home, in: CompactTabOrder.defaults), CompactTabOrder.defaults)
    let otherPins = CompactTabOrder.toggling(.spaces, in: CompactTabOrder.defaults)
    let withHome = CompactTabOrder.toggling(.home, in: otherPins)
    XCTAssertEqual(withHome, [.recents, .favorites, .personal, .shares, .home])
    XCTAssertEqual(CompactTabOrder.destinations(from: CompactTabOrder.encode(withHome)), withHome)
    XCTAssertEqual(CompactTabOrder.toggling(.home, in: withHome), otherPins)
  }

  func testDefaultsMatchAndroidAndInvalidStorageUsesDefaults() {
    XCTAssertEqual(CompactTabOrder.defaults, [.recents, .favorites, .personal, .shares, .spaces])
    XCTAssertEqual(CompactTabOrder.defaultValue, "recents,favorites,personal,shares,spaces")
    for stored in ["", "unknown", "{malformed}", ",,,", "offline,transfers"] {
      XCTAssertEqual(CompactTabOrder.destinations(from: stored), CompactTabOrder.defaults)
    }
  }

  func testUnknownAndDuplicateIdentifiersAreRemovedWithoutRestoringHiddenItems() {
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "offline,unknown,offline,transfers,personal"),
      [.offline, .transfers, .personal])
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "settings,files,offline,transfers,personal"),
      [.offline, .transfers, .personal])
  }

  func testPristineLegacyOrderUsesNewDefaultsAndCustomizedOrderMigrates() {
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "", legacy: "files,offline,transfers,settings"),
      CompactTabOrder.defaults)
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "", legacy: "settings,transfers,files,offline"),
      [.transfers, .personal, .offline])
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "", legacy: "settings,files,files,offline,unknown"),
      CompactTabOrder.defaults)
  }

  func testNewStorageTakesPrecedenceEvenWhenInvalid() {
    let legacy = "settings,transfers,files,offline"
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "spaces,recents,shares", legacy: legacy),
      [.spaces, .recents, .shares])
    XCTAssertEqual(
      CompactTabOrder.destinations(from: "invalid", legacy: legacy), CompactTabOrder.defaults)
  }

  func testNormalizationAndEncodingBoundCountAndPreserveFirstOccurrence() {
    XCTAssertEqual(CompactTabOrder.minCount, 3)
    XCTAssertEqual(CompactTabOrder.maxCount, 5)
    XCTAssertEqual(
      CompactTabOrder.normalize(
        [.offline, .offline, .transfers, .personal, .spaces, .shares, .recents]),
      [.offline, .transfers, .personal, .spaces, .shares])
    let order: [CompactTabDestination] = [.spaces, .offline, .transfers]
    XCTAssertEqual(CompactTabOrder.encode(order), "spaces,offline,transfers")
    XCTAssertEqual(CompactTabOrder.destinations(from: CompactTabOrder.encode(order)), order)
    XCTAssertEqual(CompactTabOrder.normalize([.offline, .transfers]), CompactTabOrder.defaults)
  }

  func testMovingDoesNotRestoreHiddenDestinationsOrMutateInput() {
    let original: [CompactTabDestination] = [.spaces, .offline, .personal]
    let moved = CompactTabOrder.moving(.personal, by: -1, in: original)
    XCTAssertEqual(moved, [.spaces, .personal, .offline])
    XCTAssertEqual(CompactTabOrder.moving(.personal, by: 1, in: moved), original)
    XCTAssertEqual(original, [.spaces, .offline, .personal])
    XCTAssertEqual(CompactTabOrder.moving(.spaces, by: -1, in: original), original)
    XCTAssertEqual(CompactTabOrder.moving(.personal, by: 1, in: original), original)
    XCTAssertEqual(CompactTabOrder.moving(.spaces, by: 2, in: original), original)
    XCTAssertEqual(CompactTabOrder.moving(.transfers, by: -1, in: original), original)
  }

  func testTogglingHonorsBoundsAndAppendsNewItems() {
    let minimum: [CompactTabDestination] = [.spaces, .offline, .transfers]
    XCTAssertEqual(CompactTabOrder.toggling(.offline, in: minimum), minimum)
    let four = CompactTabOrder.toggling(.personal, in: minimum)
    XCTAssertEqual(four, [.spaces, .offline, .transfers, .personal])
    XCTAssertEqual(CompactTabOrder.toggling(.personal, in: four), minimum)
    XCTAssertEqual(
      CompactTabOrder.toggling(.offline, in: CompactTabOrder.defaults), CompactTabOrder.defaults)
    let reduced = CompactTabOrder.toggling(.personal, in: CompactTabOrder.defaults)
    XCTAssertEqual(
      CompactTabOrder.toggling(.offline, in: reduced),
      [.recents, .favorites, .shares, .spaces, .offline])
  }
}
