import XCTest

@testable import Raiun

final class WorkflowDocumentPresentationTests: XCTestCase {
  func testSinglePDFNameAndStorageLimits() {
    XCTAssertTrue(WorkflowDocumentPresentation.isValidFilename("Résumé 2026.PDF"))
    XCTAssertTrue(WorkflowDocumentPresentation.isValidFilename("領収書.pdf"))
    XCTAssertTrue(
      WorkflowDocumentPresentation.isValidFilename(String(repeating: "a", count: 146) + ".pdf"))
    for name in [
      ".pdf", "Wrong.txt", "../out.pdf", "x%2Fy.pdf", "folder\\doc.pdf", " x.pdf",
      "a\nb.pdf", "\u{202E}invoice.pdf", "e\u{301}.pdf", "a#.pdf", "b?.pdf",
      String(repeating: "a", count: 147) + ".pdf", String(repeating: "日", count: 84) + ".pdf",
    ] {
      XCTAssertFalse(WorkflowDocumentPresentation.isValidFilename(name), name)
    }
  }

  func testDocumentSectionsRoundTripWithoutCuttingGraphemeClusters() {
    let first = String(repeating: "0", count: 2047) + "👩🏽‍💻"
    let text = first + String(repeating: "領収", count: 1024) + "🌍"
    let pieces = WorkflowDocumentPresentation.sections(of: text)
    XCTAssertEqual(pieces.count, 3)
    XCTAssertEqual(String(pieces[0]), first)
    XCTAssertTrue(text.utf8.elementsEqual(pieces.joined().utf8))
    XCTAssertTrue(WorkflowDocumentPresentation.sections(of: "").isEmpty)
  }
}
