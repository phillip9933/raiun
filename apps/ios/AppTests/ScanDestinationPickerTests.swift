import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class ScanDestinationPickerTests: XCTestCase {
  private let space = CloudSpace(
    id: "synthetic-project", name: "Synthetic Project",
    davRoot: URL(string: "https://cloud.example.test/dav/spaces/project")!, rootItemID: "project",
    isProject: true)

  func testCandidateKeepsExactOrdinaryChildIdentityAndParentSpace() throws {
    let root = ScanFolderCandidate(root: space)
    let expected = root.url.appendingPathComponent("Notes")
    let candidate = try XCTUnwrap(
      ScanFolderCandidate(child: folder(at: expected), in: root, expectedURL: expected))
    XCTAssertEqual(root.itemID, space.rootItemID)
    XCTAssertEqual(root.url, space.davRoot)
    XCTAssertEqual(candidate.space, space)
    XCTAssertEqual(candidate.itemID, "notes")
    XCTAssertEqual(candidate.url, expected)
  }

  func testCandidateRejectsEncryptedFilesAliasesAndForeignChildren() {
    let root = ScanFolderCandidate(root: space)
    let expected = root.url.appendingPathComponent("Notes")
    let rejected = [
      folder(at: expected, encrypted: true),
      folder(at: expected, isFolder: false),
      folder(at: expected, id: root.itemID),
      folder(at: expected, id: ""),
      folder(at: root.url.appendingPathComponent("Other/Notes")),
      folder(at: URL(string: "https://outside.example.test/dav/spaces/project/Notes")!),
      folder(at: URL(string: expected.absoluteString + "?injected=true")!),
      folder(at: URL(string: root.url.absoluteString + "/%4Eotes")!),
    ]
    for row in rejected {
      XCTAssertNil(ScanFolderCandidate(child: row, in: root, expectedURL: expected))
    }
  }

  private func folder(
    at url: URL, id: String = "notes", isFolder: Bool = true, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Notes", url: url, isFolder: isFolder, size: nil, modifiedAt: nil,
      etag: nil, isEncryptedBoundary: encrypted)
  }
}
