import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class FolderQuickFilterTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 2_000_000_000)

  func testTimelineTemporarilyOverridesTypeAndRetainsDateAndOrdinaryFileChecks() {
    var filter = FolderQuickFilter(type: .pdf, modified: .week)
    filter.timeline = .photos
    XCTAssertTrue(filter.includes(item(type: .image, age: 20), at: now))
    XCTAssertFalse(filter.includes(item(type: .pdf, age: 20), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: 8 * 86_400), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: 20, encrypted: true), at: now))
    XCTAssertFalse(filter.includes(item(type: .video, age: 20), at: now))
    filter.timeline = .media
    XCTAssertTrue(filter.includes(item(type: .video, age: 20), at: now))
    XCTAssertTrue(filter.includes(item(type: .image, age: 20), at: now))
    XCTAssertFalse(filter.includes(item(type: .audio, age: 20), at: now))
    XCTAssertFalse(filter.includes(item(type: .video, age: 20, encrypted: true), at: now))
    filter.timeline = nil
    XCTAssertTrue(filter.includes(item(type: .pdf, age: 20), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: 20), at: now))
  }

  func testTypeAndDateMustBothMatchAndOnlyOrdinaryFilesQualify() {
    let filter = FolderQuickFilter(type: .image, modified: .week)
    XCTAssertTrue(filter.includes(item(type: .image, age: 0), at: now))
    XCTAssertTrue(filter.includes(item(type: .image, age: 7 * 86_400), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: 7 * 86_400 + 1), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: -1), at: now))
    XCTAssertFalse(filter.includes(item(type: .image), at: now))
    XCTAssertFalse(filter.includes(item(type: .video, age: 0), at: now))
    XCTAssertFalse(filter.includes(item(age: 0), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: 0, folder: true), at: now))
    XCTAssertFalse(filter.includes(item(type: .image, age: 0, encrypted: true), at: now))
  }

  func testDateOnlyIgnoresMIMEAndAnyRetainsFolders() {
    let filter = FolderQuickFilter(modified: .month)
    XCTAssertTrue(filter.includes(item(age: 30 * 86_400), at: now))
    XCTAssertFalse(filter.includes(item(age: 30 * 86_400 + 1), at: now))
    XCTAssertFalse(filter.includes(item(age: 0, folder: true), at: now))
    XCTAssertTrue(FolderQuickFilter().includes(item(folder: true), at: now))
  }

  func testFileToolsMatchExactSuffixesWithoutIncludingVaultsOrFolders() {
    for (name, type) in [
      ("Plan.MD", FolderFileKind.notes), ("Work.markdown", .notes), ("Recipe.OCNOTE", .notes),
      ("Folder.tar.gz", .archives), ("Request.ocform", .forms), ("Plan.drawio", .drawings),
    ] {
      let filter = FolderQuickFilter(type: type)
      XCTAssertTrue(filter.includes(item(name: name), at: now))
      XCTAssertFalse(filter.includes(item(folder: true, name: name), at: now))
      XCTAssertFalse(filter.includes(item(encrypted: true, name: name), at: now))
      XCTAssertFalse(filter.includes(item(name: name + ".txt"), at: now))
    }
  }

  private func item(
    type: CloudItem.ListedFileType? = nil, age: TimeInterval? = nil, folder: Bool = false,
    encrypted: Bool = false, name: String = "Document.txt"
  ) -> CloudItem {
    let mime: String? =
      switch type {
      case .image: "image/jpeg"
      case .video: "video/mp4"
      case .audio: "audio/mpeg"
      case .pdf: "application/pdf"
      case nil: nil
      }
    return CloudItem(
      id: "fixed", name: name, url: URL(string: "https://cloud.example.invalid/file")!,
      isFolder: folder, size: nil, modifiedAt: age.map { now.addingTimeInterval(-$0) },
      etag: nil, isEncryptedBoundary: encrypted, listedContentType: mime)
  }
}
