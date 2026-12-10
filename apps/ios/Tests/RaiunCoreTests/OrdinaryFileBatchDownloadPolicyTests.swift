import Foundation
import XCTest

@testable import RaiunCore

final class OrdinaryFileBatchDownloadPolicyTests: XCTestCase {
  private let folder = URL(string: "https://cloud.example.invalid/dav/spaces/storage/")!

  func testExactlyTwentyFilesAreAdmittedAndEmptyOrTwentyOneAreRefused() throws {
    let twenty = (0..<20).map { file(id: String($0), leaf: "\($0).txt") }
    XCTAssertNoThrow(try OrdinaryFileBatchDownloadPolicy.validate(twenty, folder: folder))
    XCTAssertThrowsError(try OrdinaryFileBatchDownloadPolicy.validate([], folder: folder))
    XCTAssertThrowsError(
      try OrdinaryFileBatchDownloadPolicy.validate(twenty + [file()], folder: folder))
  }

  func testSameDisplayNamesNeverCollapseDistinctFileIdentities() throws {
    XCTAssertNoThrow(
      try OrdinaryFileBatchDownloadPolicy.validate(
        [file(id: "one", leaf: "one.txt"), file(id: "two", leaf: "two.txt")], folder: folder))
    XCTAssertThrowsError(
      try OrdinaryFileBatchDownloadPolicy.validate(
        [file(id: "same", leaf: "one.txt"), file(id: "same", leaf: "two.txt")], folder: folder))
    XCTAssertThrowsError(
      try OrdinaryFileBatchDownloadPolicy.validate(
        [file(id: "one"), file(id: "two")], folder: folder))
  }

  func testByteDistinctOpaqueIDsDoNotUseLinguisticDeduplication() throws {
    let composed = "caf\u{e9}"
    let decomposed = "cafe\u{301}"
    XCTAssertEqual(composed, decomposed)
    XCTAssertNoThrow(
      try OrdinaryFileBatchDownloadPolicy.validate(
        [file(id: composed, leaf: "a.txt"), file(id: decomposed, leaf: "b.txt")], folder: folder))
  }

  func testFolderEncryptedUnknownSizeWeakETagAndForeignFolderAreRefused() throws {
    for item in [
      file(isFolder: true), file(encrypted: true), file(size: nil), file(size: -1),
      file(etag: nil), file(etag: "W/\"v1\""),
      file(url: folder.appendingPathComponent("nested/file.txt")),
      file(url: URL(string: "https://other.example.invalid/dav/spaces/storage/file.txt")!),
    ] {
      XCTAssertThrowsError(try OrdinaryFileBatchDownloadPolicy.validate([item], folder: folder))
    }
  }

  private func file(
    id: String = "file", leaf: String = "file.txt", isFolder: Bool = false,
    encrypted: Bool = false, size: Int64? = 4, etag: String? = "\"v1\"", url: URL? = nil
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Same displayed name.txt", url: url ?? folder.appendingPathComponent(leaf),
      isFolder: isFolder, size: size, modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }
}
