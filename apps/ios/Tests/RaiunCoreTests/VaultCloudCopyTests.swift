import Foundation
import XCTest

@testable import RaiunCore

final class VaultCloudCopyTests: XCTestCase {
  func testShortReadsRequireExactLengthAndEOF() throws {
    var pieces = [Data([1]), Data([2, 3]), Data([4])].makeIterator()
    let copy = try VaultCloudCopy.contents(length: 4) { _ in pieces.next() }
    XCTAssertEqual(copy, Data([1, 2, 3, 4]))
    XCTAssertThrowsError(try VaultCloudCopy.contents(length: 1) { _ in Data() })
    XCTAssertThrowsError(try VaultCloudCopy.contents(length: 2) { _ in Data([1]) })
    XCTAssertThrowsError(try VaultCloudCopy.contents(length: 1) { _ in Data([1, 2]) })
    XCTAssertThrowsError(
      try VaultCloudCopy.contents(length: .max) { _ in
        XCTFail()
        return nil
      })
  }

  private typealias Remote = FolderSyncDecision.Remote
  private typealias Entry = FolderSyncReview.Entry<FolderSyncDecision.Observation<Remote>>

  private func file(_ name: String, size: Int64? = 12) throws -> Entry {
    let remote = try XCTUnwrap(Remote(resourceID: "cloud-id", etag: "\"etag\"", size: size))
    return .init(name: name, value: .file(remote))
  }

  func testCloudImportRequiresCompleteUniqueOrdinaryFileAndExactEvidence() throws {
    let rows: [Entry] = [
      try file("Item"), try file("ITEM"), try file("folder.vault"), try file(".hidden"),
      try file("RAIUN SERVER COPY-test.txt"), try file("bad/name"), try file("photo.jpg"),
      try file("empty", size: 0),
      try file("oversized", size: 16_777_217), try file("no-size", size: nil),
      .init(name: "unverified", value: .unverified), .init(name: "not-file", value: .nonFile),
    ]
    XCTAssertThrowsError(try VaultCloudCopy.sources(.init(entries: rows, complete: false)))
    let selected = try VaultCloudCopy.sources(.init(entries: rows, complete: true))
    XCTAssertEqual(selected.map(\.name), ["photo.jpg"])
    let source = try XCTUnwrap(selected.first)
    XCTAssertEqual(source.version.resourceID, "cloud-id")
    XCTAssertEqual(source.version.etag, "\"etag\"")
    XCTAssertEqual(source.length, 12)
  }

  func testPlaintextCopyDoesNotReuseOriginalNameOrAnotherReview() throws {
    let a = try VaultCloudCopy.Export(original: "Diary.md", length: 1)
    let b = try VaultCloudCopy.Export(original: "Diary.md", length: 16_777_216)
    XCTAssertNotEqual(a.filename, b.filename)
    XCTAssertEqual(a.filename, "Diary-" + a.id.uuidString.lowercased() + ".md")
    for name in [
      "Raiun server copy-budget.txt", "private.vault", "../escape", ".hidden", "empty.", "a:b",
      "CON.txt",
    ] {
      XCTAssertThrowsError(try VaultCloudCopy.Export(original: name, length: 4))
    }
    for size: Int64 in [0, -1, 16_777_217, .max] {
      XCTAssertThrowsError(try VaultCloudCopy.Export(original: "ok.txt", length: size))
    }
  }
}
