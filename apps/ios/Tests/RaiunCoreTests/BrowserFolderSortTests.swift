import Foundation
import XCTest

@testable import RaiunCore

final class BrowserFolderSortTests: XCTestCase {
  func testFoldersStayFirstInEveryCriterionAndDirection() {
    let folder = item("folder", name: "z", folder: true, size: 100, modified: 100)
    let file = item("file", name: "a", size: 1, modified: 1)
    for criterion in BrowserFolderSort.Criterion.allCases {
      for ascending in [true, false] {
        XCTAssertEqual(
          BrowserFolderSort(criterion: criterion, ascending: ascending)
            .sorted([file, folder]).map(\.id), ["folder", "file"])
      }
    }
  }

  func testNameDirectionAndCaseInsensitiveIdentityTies() {
    let items = [item("b", name: "same"), item("a", name: "SAME"), item("c", name: "z")]
    XCTAssertEqual(BrowserFolderSort().sorted(items).map(\.id), ["a", "b", "c"])
    XCTAssertEqual(BrowserFolderSort(ascending: false).sorted(items).map(\.id), ["c", "a", "b"])
    XCTAssertEqual(BrowserFolderSort().sorted(Array(items.reversed())).map(\.id), ["a", "b", "c"])
  }

  func testMissingDatesAndSizesAreZeroAndNameBreaksTies() {
    let items = [
      item("value", name: "c", size: 5, modified: 5),
      item("missing", name: "b"), item("zero", name: "a", size: 0, modified: 0),
    ]
    for criterion in [BrowserFolderSort.Criterion.size, .dateModified] {
      XCTAssertEqual(
        BrowserFolderSort(criterion: criterion).sorted(items).map(\.id),
        ["zero", "missing", "value"])
      XCTAssertEqual(
        BrowserFolderSort(criterion: criterion, ascending: false).sorted(items).map(\.id),
        ["value", "missing", "zero"])
    }
  }

  func testCreationUsesOnlySuppliedMetadataAndSnapshotsItOnce() {
    let items = [
      item("old", name: "a", modified: 900), item("new", name: "b", modified: 1),
      item("unknown", name: "c", modified: 999),
    ]
    var calls = [String: Int]()
    let sorted = BrowserFolderSort(criterion: .dateCreated).sorted(items) { item in
      calls[item.id, default: 0] += 1
      let timestamps: [String: TimeInterval] = ["old": 1, "new": 2]
      return .init(createdAt: timestamps[item.id].map { Date(timeIntervalSince1970: $0) })
    }
    XCTAssertEqual(sorted.map(\.id), ["unknown", "old", "new"])
    XCTAssertEqual(calls, ["old": 1, "new": 1, "unknown": 1])
    XCTAssertEqual(
      BrowserFolderSort(criterion: .dateCreated).sorted(items).map(\.id),
      ["old", "new", "unknown"])
  }

  func testTypeUsesLastExtensionThenMimeIncludingBlankSuffix() {
    let items = [
      item("zip", name: "archive.tar.ZIP"), item("mime", name: "README"),
      item("blank", name: "trailing. "), item("dot", name: ".env"),
      item("unknown", name: "LICENSE"),
    ]
    let metadata: (CloudItem) -> BrowserFolderSort.Metadata = { item in
      .init(mimeType: item.id == "mime" || item.id == "blank" ? "text/plain" : nil)
    }
    XCTAssertEqual(
      BrowserFolderSort(criterion: .fileType).sorted(items, metadata: metadata).map(\.id),
      ["unknown", "dot", "mime", "blank", "zip"])
  }

  func testSameNameAndIDUsesURLAndDoesNotMutateInput() {
    let first = item("same", name: "same", path: "a")
    let second = item("same", name: "same", path: "b")
    let original = [second, first]
    for ascending in [true, false] {
      XCTAssertEqual(BrowserFolderSort(ascending: ascending).sorted(original), [first, second])
    }
    XCTAssertEqual(original, [second, first])
  }

  private func item(
    _ id: String, name: String, folder: Bool = false, size: Int64? = nil,
    modified: TimeInterval? = nil, path: String? = nil
  ) -> CloudItem {
    CloudItem(
      id: id, name: name,
      url: URL(string: "https://example.invalid/dav/" + (path ?? id))!,
      isFolder: folder, size: size, modifiedAt: modified.map { Date(timeIntervalSince1970: $0) },
      etag: nil)
  }
}
