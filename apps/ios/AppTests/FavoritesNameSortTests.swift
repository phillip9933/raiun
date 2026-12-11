import Foundation
import XCTest

@testable import Raiun

final class FavoritesNameSortTests: XCTestCase {
  func testNameSortUsesNaturalNameOrderAndReversesDeterministicTies() {
    let rows = [
      Row(name: "Z.txt", space: "space", resource: "z"),
      Row(name: "File10.txt", space: "space", resource: "10"),
      Row(name: "File2.txt", space: "space", resource: "b"),
      Row(name: "File2.txt", space: "space", resource: "a"),
    ]

    XCTAssertEqual(
      FavoriteNameSort.ordered(rows, ascending: true, key: \.sortKey).map(\.resource),
      ["a", "b", "10", "z"])
    XCTAssertEqual(
      FavoriteNameSort.ordered(rows, ascending: false, key: \.sortKey).map(\.resource),
      ["z", "10", "b", "a"])
  }

  func testNameSortUsesExactSpaceAndResourceBytesForTies() {
    let rows = [
      Row(name: "Same", space: "a", resource: "b"),
      Row(name: "Same", space: "b", resource: "a"),
      Row(name: "Same", space: "a", resource: "a"),
    ]

    XCTAssertEqual(
      FavoriteNameSort.ordered(rows, ascending: true, key: \.sortKey)
        .map { "\($0.space):\($0.resource)" },
      ["a:a", "a:b", "b:a"])
    XCTAssertEqual(
      FavoriteNameSort.ordered(rows, ascending: false, key: \.sortKey)
        .map { "\($0.space):\($0.resource)" },
      ["b:a", "a:b", "a:a"])
  }

  private struct Row {
    let name: String
    let space: String
    let resource: String

    var sortKey: FavoriteNameSortKey {
      FavoriteNameSortKey(
        name: name, spaceID: Data(space.utf8), resourceID: Data(resource.utf8))
    }
  }
}
