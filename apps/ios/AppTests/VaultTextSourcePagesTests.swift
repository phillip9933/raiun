#if RAIUN_VAULT_LINKED
  import Foundation
  import XCTest
  @testable import Raiun

  final class VaultTextSourcePagesTests: XCTestCase {
    private let limit = 256 * 1_024
    private let target = VaultTextSourcePages.pageTarget
    private let bom = Data([0xef, 0xbb, 0xbf])

    func testExactSourceAtUnicodeAndLineBoundaries() throws {
      let prefix = String(repeating: "x", count: target - 1)
      for cluster in ["\r\n", "e\u{301}", "家", "👨‍👩‍👧‍👦"] {
        let data = bom + Data((prefix + cluster + "tail").utf8)
        var pages = try XCTUnwrap(VaultTextSourcePages(bytes: data, limit: limit))
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(Data(pages.current.utf8), Data((prefix + cluster).utf8))
        XCTAssertTrue(pages.move(to: 1, from: pages.pageID))
        XCTAssertEqual(pages.current, "tail")
        XCTAssertEqual(pages.bytes, data)
      }
    }

    func testEditingMultiplePagesPreservesUntouchedBytesAndOriginalBOM() throws {
      let first = String(repeating: "a", count: target)
      let middle = String(repeating: "e\u{301}\t", count: target / 4)
      let data = bom + Data((first + middle + "end").utf8)
      var pages = try XCTUnwrap(VaultTextSourcePages(bytes: data, limit: limit))
      XCTAssertEqual(pages.count, 3)
      XCTAssertTrue(pages.replace("# New\r\n", on: pages.pageID))
      XCTAssertTrue(pages.move(to: 2, from: pages.pageID))
      XCTAssertTrue(pages.replace("", on: pages.pageID))
      XCTAssertFalse(pages.isEmpty)
      XCTAssertTrue(pages.move(to: 0, from: pages.pageID))
      XCTAssertEqual(pages.current, "# New\r\n")
      XCTAssertEqual(pages.bytes, bom + Data(("# New\r\n" + middle).utf8))
      let reopened = try XCTUnwrap(VaultTextSourcePages(bytes: pages.bytes, limit: limit))
      XCTAssertEqual(reopened.bytes, pages.bytes)
      XCTAssertEqual(reopened.byteCount, pages.bytes.count)
    }

    func testMarkdownToolsOnMultiplePagesKeepTheOtherPagesAndEnforceWholeFileLimit() throws {
      let line = "Title\r\n"
      let first = line + String(repeating: "x", count: target - line.utf8.count - 2) + "\r\n"
      let last = "📝 Blog"
      let input = bom + Data((first + last).utf8)
      var pages = try XCTUnwrap(VaultTextSourcePages(bytes: input, limit: input.count + 6))
      let heading = try XCTUnwrap(
        DocumentSourceEdit.heading.apply(to: pages.current, selection: 0..<5))
      XCTAssertTrue(pages.replace(heading.text, on: pages.pageID))
      XCTAssertTrue(pages.move(to: 1, from: pages.pageID))
      let bold = try XCTUnwrap(DocumentSourceEdit.bold.apply(to: pages.current, selection: 2..<6))
      XCTAssertTrue(pages.replace(bold.text, on: pages.pageID))
      let expected = "# " + first + "📝 **Blog**"
      XCTAssertEqual(pages.bytes, bom + Data(expected.utf8))
      XCTAssertEqual(VaultMarkdownPreviewPages.pages(for: pages.fullText)?.joined(), expected)
      let over = try XCTUnwrap(
        DocumentSourceEdit.italic.apply(to: pages.current, selection: bold.selection))
      XCTAssertFalse(pages.replace(over.text, on: pages.pageID))
      XCTAssertEqual(pages.bytes, bom + Data(expected.utf8))
    }

    func testOldFieldCannotEditAfterPageChangeReturnOrReopen() throws {
      let data = Data(repeating: 97, count: target + 1)
      var pages = try XCTUnwrap(VaultTextSourcePages(bytes: data, limit: limit))
      let old = pages.pageID
      XCTAssertFalse(pages.move(to: -1, from: old))
      XCTAssertFalse(pages.move(to: 2, from: old))
      XCTAssertTrue(pages.move(to: 1, from: old))
      XCTAssertFalse(pages.replace("stale", on: old))
      XCTAssertFalse(pages.move(to: 0, from: old))
      XCTAssertTrue(pages.move(to: 0, from: pages.pageID))
      XCTAssertFalse(pages.replace("stale", on: old))
      var reopened = try XCTUnwrap(VaultTextSourcePages(bytes: data, limit: limit))
      XCTAssertFalse(reopened.replace("stale", on: pages.pageID))
      XCTAssertEqual(pages.bytes, data)
      XCTAssertEqual(reopened.bytes, data)
    }

    func testTotalBudgetIncludesAllPagesAndPrefixWithNoPartialChange() throws {
      let data = bom + Data(repeating: 97, count: limit - bom.count)
      var pages = try XCTUnwrap(VaultTextSourcePages(bytes: data, limit: limit))
      XCTAssertFalse(pages.replace(pages.current + "x", on: pages.pageID))
      XCTAssertFalse(pages.replace("a\u{0}b", on: pages.pageID))
      XCTAssertEqual(pages.bytes, data)
      XCTAssertTrue(pages.replace(String(pages.current.dropLast()), on: pages.pageID))
      XCTAssertTrue(pages.move(to: 1, from: pages.pageID))
      XCTAssertFalse(pages.replace(pages.current + "é", on: pages.pageID))
      XCTAssertTrue(pages.replace(pages.current + "x", on: pages.pageID))
      XCTAssertEqual(pages.byteCount, limit)
      XCTAssertEqual(pages.bytes.count, limit)
    }

    func testLargeOnlinePagesKeepEditsBoundedAndPreserveSavedBytes() throws {
      let extent = 32 * 1_024 * 1_024
      let text = String(repeating: "Example line 📝\r\n", count: 35_000)
      let original = bom + Data(text.utf8)
      XCTAssertGreaterThan(original.count, limit)
      var pages = try XCTUnwrap(
        VaultTextSourcePages(bytes: original, limit: extent, boundedPages: true))
      XCTAssertEqual(pages.bytes, original)
      XCTAssertFalse(pages.hasEdits)
      let old = pages.current
      XCTAssertFalse(pages.replace(String(repeating: "a", count: 2 * target + 1), on: pages.pageID))
      XCTAssertTrue(pages.replace("Draft", on: pages.pageID))
      XCTAssertTrue(pages.hasEdits)
      XCTAssertTrue(pages.replace(old, on: pages.pageID))
      XCTAssertFalse(pages.hasEdits)
      XCTAssertTrue(pages.move(to: pages.count - 1, from: pages.pageID))
      XCTAssertTrue(pages.replace("Newest", on: pages.pageID))
      XCTAssertTrue(pages.hasEdits)
      pages.markSaved()
      XCTAssertFalse(pages.hasEdits)
      XCTAssertTrue(pages.bytes.starts(with: bom))
      XCTAssertTrue(pages.bytes.suffix(6).elementsEqual(Data("Newest".utf8)))
    }

    func testLargeOnlineTextSealsAndDecodesThroughTheLinkedBridge() async throws {
      let scope = VaultCodecScope(
        accountID: "synthetic", server: URL(string: "https://vault.example.invalid")!,
        spaceID: "space", rootID: "root", epoch: UUID())
      let owner = VaultCodecOwner(scope: scope)
      let proof = Data(
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
          .utf8)
      try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
      let data = bom + Data(String(repeating: "Raiun synthetic line 📝\r\n", count: 15_000).utf8)
      XCTAssertGreaterThan(data.count, limit)
      let sealed = try await VaultTextCiphertextStage.seal(
        data, using: owner, scope: scope, format: .onlineText)
      XCTAssertNotEqual(data, sealed.bytes)
      let opened = try await owner.withDecodedContent(
        sealed.bytes, expectedPlaintextLength: data.count, scope: scope, media: true
      ) { (bytes: borrowing VaultContentBytes) in try bytes.editorBytes() }
      XCTAssertEqual(opened, data)
      await owner.seal()
    }

    func testLargeOnlineEditRejectsAnOversizedGraphemeBeforeMountingIt() {
      let hugeCluster = "e" + String(repeating: "\u{301}", count: 32 * 1_024 + 1)
      XCTAssertNil(
        VaultTextSourcePages(
          bytes: Data(hugeCluster.utf8), limit: 32 * 1_024 * 1_024, boundedPages: true))
    }

    func testSmallFileAndInvalidInput() throws {
      XCTAssertNil(VaultTextSourcePages(bytes: Data(repeating: 97, count: limit + 1), limit: limit))
      XCTAssertNil(VaultTextSourcePages(bytes: Data([0xff]), limit: limit))
      XCTAssertNil(VaultTextSourcePages(bytes: Data([0]), limit: limit))
      let text = String(repeating: "abc\n", count: target / 4)
      var pages = try XCTUnwrap(VaultTextSourcePages(bytes: Data(text.utf8), limit: limit))
      XCTAssertEqual(pages.count, 1)
      XCTAssertEqual(pages.current, text)
      XCTAssertTrue(pages.replace("", on: pages.pageID))
      XCTAssertTrue(pages.isEmpty)
      XCTAssertTrue(pages.bytes.isEmpty)
    }
  }
#endif
