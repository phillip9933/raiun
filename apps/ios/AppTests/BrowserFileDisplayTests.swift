import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class BrowserFileDisplayTests: XCTestCase {
  func testHiddenFilterAppliesToFilesAndFoldersBeforeMatchingCanonicalNames() {
    let hiddenFile = item(".config.json")
    let hiddenFolder = item(".config", isFolder: true)
    let ordinary = item("config.json")
    var options = BrowserFileDisplay(showExtensions: false)

    XCTAssertFalse(options.includes(hiddenFile, matching: "config"))
    XCTAssertFalse(options.includes(hiddenFolder, matching: ""))
    XCTAssertTrue(options.includes(ordinary, matching: ".json"))
    XCTAssertFalse(options.includes(ordinary, matching: "different"))

    options.showHidden = true
    XCTAssertTrue(options.includes(hiddenFile, matching: "config"))
    XCTAssertTrue(options.includes(hiddenFolder, matching: ""))
  }

  func testHidingExtensionsPreservesFoldersDotfilesAndCanonicalIdentity() {
    let options = BrowserFileDisplay(showExtensions: false)
    let archive = item("café.tar.gz")
    XCTAssertEqual(options.name(for: archive), "café.tar")
    XCTAssertEqual(options.name(for: item(".profile.json")), ".profile.json")
    XCTAssertEqual(options.name(for: item("archive.v2", isFolder: true)), "archive.v2")
    XCTAssertEqual(options.name(for: item("README")), "README")
    XCTAssertEqual(BrowserFileDisplay().name(for: archive), archive.name)
    XCTAssertEqual(archive.name, "café.tar.gz")
    XCTAssertEqual(archive.id, "opaque-café.tar.gz")
    XCTAssertEqual(archive.url.lastPathComponent, "café.tar.gz")
  }

  private func item(_ name: String, isFolder: Bool = false) -> CloudItem {
    CloudItem(
      id: "opaque-\(name)", name: name,
      url: URL(string: "https://cloud.example.invalid/dav")!.appendingPathComponent(name),
      isFolder: isFolder, size: nil, modifiedAt: nil, etag: nil)
  }
}
