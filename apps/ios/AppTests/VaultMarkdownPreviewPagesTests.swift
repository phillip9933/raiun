#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  final class VaultMarkdownPreviewPagesTests: XCTestCase {
    func testDocumentBeyondFormerLimitIsAvailableWithoutChangingSource() throws {
      let source = String(repeating: "# Heading\n\nBody text.\n", count: 2_000)
      let pages = try XCTUnwrap(VaultMarkdownPreviewPages.pages(for: source))
      XCTAssertGreaterThan(pages.count, 1)
      XCTAssertEqual(Data(pages.joined().utf8), Data(source.utf8))
      XCTAssertTrue(pages.allSatisfy { $0.utf8.count <= VaultMarkdownPreviewPages.pageByteLimit })
      XCTAssertFalse(MarkdownPreviewBlock.render(try XCTUnwrap(pages.last)).isEmpty)
    }

    func testUnicodeAndLongLinesArePreservedAtPageBoundaries() throws {
      let source =
        String(repeating: "a", count: VaultMarkdownPreviewPages.pageByteLimit - 1)
        + String(repeating: "📝é日", count: 3_000)
      let pages = try XCTUnwrap(VaultMarkdownPreviewPages.pages(for: source))
      XCTAssertEqual(Data(pages.joined().utf8), Data(source.utf8))
      XCTAssertTrue(pages.allSatisfy { $0.utf8.count <= VaultMarkdownPreviewPages.pageByteLimit })
      XCTAssertFalse(pages.contains { $0.contains("\u{fffd}") })
    }

    func testPrefersLineBoundaryAndEnforcesVaultLimit() throws {
      let prefix = String(repeating: "a", count: VaultMarkdownPreviewPages.pageByteLimit - 100)
      let pages = try XCTUnwrap(VaultMarkdownPreviewPages.pages(for: prefix + "\n" + prefix))
      XCTAssertEqual(pages.first, prefix + "\n")
      let maximum = EncryptedOfflineFileEnvelope.maximumPlaintextBytes
      XCTAssertNotNil(VaultMarkdownPreviewPages.pages(for: String(repeating: "x", count: maximum)))
      XCTAssertNil(VaultMarkdownPreviewPages.pages(for: String(repeating: "x", count: maximum + 1)))
      XCTAssertEqual(VaultMarkdownPreviewPages.pages(for: ""), [""])
    }

    func testPagedPreviewKeepsLinksAndImagesInert() throws {
      let source =
        String(repeating: "text\n\n", count: 3_000)
        + "[Link](https://link.invalid) ![Image](https://image.invalid/a.png)"
      let pages = try XCTUnwrap(VaultMarkdownPreviewPages.pages(for: source))
      let blocks = MarkdownPreviewBlock.render(try XCTUnwrap(pages.last))
      XCTAssertFalse(blocks.isEmpty)
      for block in blocks {
        for run in block.content.runs {
          XCTAssertNil(run.link)
          XCTAssertNil(run.imageURL)
        }
      }
    }
  }
#endif
