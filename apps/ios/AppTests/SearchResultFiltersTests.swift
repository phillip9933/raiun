import Foundation
import XCTest

@testable import Raiun
@testable import RaiunCore

final class SearchResultFiltersTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 40 * 86_400)

  func testTypeSizeAndDateIntersectWithoutReorderingServerResults() {
    let weekAgo = now.addingTimeInterval(-7 * 86_400)
    let first = locator("first", media: .image, size: 1_000_000, date: weekAgo)
    let second = locator("second", media: .image, size: 9_999_999, date: now)
    let results = [
      first,
      locator("small", media: .image, size: 999_999, date: now),
      locator("old", media: .image, size: 2_000_000, date: weekAgo.addingTimeInterval(-1)),
      locator("folder", folder: true, media: .image, size: 2_000_000, date: now),
      locator("future", media: .image, size: 2_000_000, date: now.addingTimeInterval(1)),
      locator("unknown-type", size: 2_000_000, date: now),
      locator("unknown-date", media: .image, size: 2_000_000),
      second,
    ]

    let filters = SearchResultFilters(type: .images, size: .medium, modified: .week)
    XCTAssertEqual(filters.activeCount, 3)
    XCTAssertEqual(filters.apply(to: results, now: now), [first, second])
    XCTAssertEqual(SearchResultFilters().apply(to: results, now: now), results)
  }

  func testSizeBoundariesExcludeFoldersZeroAndMissingSizes() {
    let small = locator("small", size: 1)
    let medium = locator("medium", size: 1_000_000)
    let large = locator("large", size: 10_000_000)
    let results = [
      locator("folder", folder: true, size: 50), locator("missing"), locator("zero", size: 0),
      locator("negative", size: -1), small, medium, large,
    ]

    XCTAssertEqual(SearchResultFilters(size: .small).apply(to: results, now: now), [small])
    XCTAssertEqual(SearchResultFilters(size: .medium).apply(to: results, now: now), [medium])
    XCTAssertEqual(SearchResultFilters(size: .large).apply(to: results, now: now), [large])
  }

  func testKindsWorkWithoutMIMEAndModifiedFilterIncludesDatedFolders() {
    let monthAgo = now.addingTimeInterval(-30 * 86_400)
    let folder = locator("folder", folder: true, date: monthAgo)
    let unknown = locator("unknown")
    let pdf = locator("pdf", media: .pdf, date: now)
    let epoch = locator("epoch", date: Date(timeIntervalSince1970: 0))
    let results = [folder, unknown, pdf, epoch]

    XCTAssertEqual(
      SearchResultFilters(type: .files).apply(to: results, now: now), [unknown, pdf, epoch])
    XCTAssertEqual(SearchResultFilters(type: .folders).apply(to: results, now: now), [folder])
    XCTAssertEqual(SearchResultFilters(type: .pdf).apply(to: results, now: now), [pdf])
    XCTAssertEqual(
      SearchResultFilters(modified: .month).apply(to: results, now: now), [folder, pdf])
  }

  private func locator(
    _ name: String, folder: Bool = false, media: CloudItem.ListedFileType? = nil,
    size: Int64? = nil, date: Date? = nil
  ) -> SearchLocator {
    let root = URL(string: "https://example.invalid/dav/spaces/space")!
    let space = CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root")
    return SearchLocator(
      accountID: "test-account", space: space, resourceID: name,
      url: root.appendingPathComponent(name), name: name, isFolder: folder, listedFileType: media,
      size: size, modifiedAt: date)
  }
}
