import Foundation
import XCTest

@testable import RaiunCore

final class TextEditorDocumentTests: XCTestCase {
  func testBOMMixedNewlinesAndUnicodeRoundTripWithoutNormalization() throws {
    for bom in [Data(), Data([0xef, 0xbb, 0xbf])] {
      let text = "Line one\r\n日本語 🗂\n\r\tCafe\u{301}\u{feff}end\r"
      let bytes = bom + Data(text.utf8)
      let document = try open(bytes)
      XCTAssertEqual(document.hasUTF8BOM, !bom.isEmpty)
      XCTAssertEqual(Data(document.text.utf8), Data(text.utf8))
      XCTAssertEqual(document.encodedBytes, bytes)
      XCTAssertFalse(document.hasChanges)
      let unchanged = try document.replacingText(document.text)
      XCTAssertEqual(unchanged.encodedBytes, bytes)
      XCTAssertFalse(unchanged.hasChanges)
      let edited = try document.replacingText(text + "\nAdded")
      XCTAssertEqual(edited.encodedBytes, bytes + Data("\nAdded".utf8))
      XCTAssertTrue(edited.hasChanges)
      XCTAssertEqual(edited.baseETag, "\"v1\"")
      XCTAssertFalse(try edited.replacingText(document.text).hasChanges)
    }
    let doubleMark = Data([0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf])
    let marked = try open(doubleMark)
    XCTAssertEqual(Data(marked.text.utf8), Data([0xef, 0xbb, 0xbf]))
    XCTAssertEqual(try marked.replacingText(marked.text).encodedBytes, doubleMark)
  }

  func testCanonicallyEquivalentEditsAreByteChangesAndDoNotRebaseTheOriginal() throws {
    let original = "\u{e9}"
    let replacement = "e\u{301}"
    XCTAssertEqual(original, replacement)
    let document = try open(Data(original.utf8))
    let edited = try document.replacingText(replacement)
    XCTAssertTrue(edited.hasChanges)
    XCTAssertEqual(edited.encodedBytes, Data(replacement.utf8))
    XCTAssertEqual(document.encodedBytes, Data(original.utf8))
    XCTAssertFalse(try edited.replacingText(original).hasChanges)
  }

  func testOrdinaryEligibilityUsesAndroidTextMIMEOrExtensionButNeverFolderOrVault() throws {
    for name in [
      "notes.TXT", "a.md", "a.markdown", "a.json", "a.xml", "a.yaml", "a.yml", "a.csv", "a.log",
      "a.ini", "a.conf",
    ] {
      XCTAssertNoThrow(try TextEditorDocument.validateEligibility(for: item(name: name)))
    }
    XCTAssertNoThrow(
      try TextEditorDocument.validateEligibility(for: item(name: "README"), mimeType: "text/plain"))
    for value in [
      item(name: "a.pdf"), item(name: "txt"), item(folder: true), item(encrypted: true),
    ] {
      expect(.notEditable) { try TextEditorDocument.validateEligibility(for: value) }
    }
    expect(.notEditable) {
      try TextEditorDocument.validateEligibility(for: item(folder: true), mimeType: "text/plain")
    }
  }

  func testStrictUTF8RejectsTruncationOverlongSurrogateAndOtherEncodings() {
    let malformed: [[UInt8]] = [
      [0xc3], [0xc0, 0xaf], [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80], [0xff],
      [0xff, 0xfe, 0x41, 0x00], [0xfe, 0xff, 0x00, 0x41], [0xef, 0xbb, 0xbf, 0xc3],
    ]
    for bytes in malformed { expect(.malformedUTF8) { _ = try open(Data(bytes)) } }
    XCTAssertNoThrow(try open(Data("Actual replacement character: \u{fffd}".utf8)))
  }

  func testBinaryControlsCannotEnterTheDocumentOrAnEditedPayload() throws {
    let document = try open(Data("Original".utf8))
    for scalar in [UInt32(0), 1, 8, 11, 12, 14, 31, 127] {
      let text = "a" + String(UnicodeScalar(scalar)!) + "b"
      expect(.binaryContent) { _ = try open(Data(text.utf8)) }
      expect(.binaryContent) { _ = try document.replacingText(text) }
    }
    XCTAssertEqual(document.encodedBytes, Data("Original".utf8))
  }

  func testByteCeilingIncludesBOMAndMultibyteEdits() throws {
    let limit = TextEditorDocument.maximumBytes
    let maximum = Data(repeating: 0x61, count: limit)
    XCTAssertEqual(try open(maximum).encodedBytes, maximum)
    expect(.oversized) { _ = try open(maximum + Data([0x61])) }
    let emptyBOM = try open(Data([0xef, 0xbb, 0xbf]))
    XCTAssertTrue(emptyBOM.text.isEmpty)
    let fitted = String(repeating: "a", count: limit - 3)
    XCTAssertEqual(try emptyBOM.replacingText(fitted).encodedBytes.count, limit)
    expect(.oversized) { _ = try emptyBOM.replacingText(fitted + "b") }
    let document = try open(Data())
    XCTAssertFalse(document.hasChanges)
    expect(.oversized) {
      _ = try document.replacingText(String(repeating: "é", count: limit / 2 + 1))
    }
  }

  func testMissingNegativeAndMismatchedLengthsAreDistinctFromOversizedContent() {
    for size in [nil, Int64(-1)] {
      expect(.invalidSize) { try TextEditorDocument.validateEligibility(for: item(size: size)) }
    }
    expect(.lengthMismatch) {
      _ = try TextEditorDocument(item: item(size: 1), bytes: Data(), verifiedETag: "\"v1\"")
    }
    expect(.oversized) {
      try TextEditorDocument.validateEligibility(
        for: item(size: Int64(TextEditorDocument.maximumBytes + 1)))
    }
  }

  func testOnlyExactStrongDownloadedVersionIsAcceptedIncludingOpaqueUnicode() throws {
    for version in [nil, "", "v1", "W/\"v1\"", " \"v1\"", "\"v1\" ", "\"a\nb\""] {
      expect(.invalidVersion) {
        _ = try TextEditorDocument(item: item(etag: version), bytes: Data(), verifiedETag: "\"v1\"")
      }
    }
    expect(.invalidVersion) {
      _ = try TextEditorDocument(item: item(), bytes: Data(), verifiedETag: "W/\"v1\"")
    }
    expect(.versionMismatch) {
      _ = try TextEditorDocument(item: item(), bytes: Data(), verifiedETag: "\"v2\"")
    }
    // The established strong-tag grammar accepts Latin-1 but rejects combining marks.
    let latin1 = "\"\u{e9}\""
    let accepted = try TextEditorDocument(
      item: item(etag: latin1), bytes: Data(), verifiedETag: latin1)
    XCTAssertEqual(Data(accepted.baseETag.utf8), Data(latin1.utf8))
    expect(.invalidVersion) {
      _ = try TextEditorDocument(
        item: item(etag: latin1), bytes: Data(), verifiedETag: "\"e\u{301}\"")
    }
  }

  private func open(_ bytes: Data) throws -> TextEditorDocument {
    try TextEditorDocument(
      item: item(size: Int64(bytes.count)), bytes: bytes, verifiedETag: "\"v1\"")
  }

  private func item(
    name: String = "notes.txt", size: Int64? = 0, etag: String? = "\"v1\"",
    folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: "synthetic-text", name: name,
      url: URL(string: "https://cloud.example.test/dav/spaces/storage/notes.txt")!,
      isFolder: folder, size: size, modifiedAt: nil, etag: etag,
      isEncryptedBoundary: encrypted)
  }

  private func expect(
    _ error: TextEditorError, file: StaticString = #filePath, line: UInt = #line,
    operation: () throws -> Void
  ) {
    XCTAssertThrowsError(try operation(), file: file, line: line) {
      XCTAssertEqual($0 as? TextEditorError, error, file: file, line: line)
    }
  }
}
