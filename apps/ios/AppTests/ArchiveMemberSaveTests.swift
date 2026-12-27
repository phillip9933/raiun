import XCTest

@testable import Raiun

final class ArchiveMemberSaveTests: XCTestCase {
  func testNestedMemberUsesOneExactLeafIncludingAtSizeLimit() {
    XCTAssertEqual(
      ArchiveMemberSaveCandidate.safeLeaf(path: "photos/山.png", size: 8_388_608, isFolder: false),
      "山.png")
    XCTAssertEqual(
      ArchiveMemberSaveCandidate.safeLeaf(path: "empty", size: 0, isFolder: false), "empty")
  }

  func testRejectsDirectoriesOutOfBoundsAndUnsafeLeafNames() {
    XCTAssertNil(ArchiveMemberSaveCandidate.safeLeaf(path: "folder", size: 0, isFolder: true))
    XCTAssertNil(
      ArchiveMemberSaveCandidate.safeLeaf(path: "large", size: 8_388_609, isFolder: false))
    XCTAssertNil(ArchiveMemberSaveCandidate.safeLeaf(path: "negative", size: -1, isFolder: false))
    for path in [
      "folder/", "folder/..", "hidden/.name", "dir/file.", "dir/file%2Fpart", "dir/\u{200E}x",
    ] {
      XCTAssertNil(ArchiveMemberSaveCandidate.safeLeaf(path: path, size: 1, isFolder: false))
    }
  }
}
