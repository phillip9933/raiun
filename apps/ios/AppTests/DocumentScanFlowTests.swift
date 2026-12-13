import Foundation
import XCTest

@testable import Raiun

final class DocumentScanFlowTests: XCTestCase {
  func testOnlyCompletedLocalReviewRetainsPagesDuringInterruption() {
    var flow = DocumentScanFlow<[Int]>()
    XCTAssertFalse(flow.retainsPagesDuringInterruption)
    guard case .camera(let id) = flow else { return XCTFail("Expected camera") }
    flow.finish(id, pages: [1, 2], count: 2, maximum: 20, active: true)
    XCTAssertTrue(flow.retainsPagesDuringInterruption)
    flow = .batch
    XCTAssertFalse(flow.retainsPagesDuringInterruption)
    flow = .closed
    XCTAssertFalse(flow.retainsPagesDuringInterruption)
  }

  func testScanNameUsesOneFormatSuffixAndPreservesTheRestOfTheName() {
    for input in [" Notes.v2.PDF ", "Notes.v2.jpg", "Notes.v2.JpEg", "Notes.v2"] {
      XCTAssertEqual(ScanFileName.base(input), "Notes.v2")
    }
    XCTAssertEqual(ScanFileName.base("領収書.12.31.pdf"), "領収書.12.31")
    XCTAssertEqual(ScanFileName.base("Notes.pdf.bak"), "Notes.pdf.bak")
    XCTAssertTrue(ScanFileName.base(" .pdf ").isEmpty)
    XCTAssertTrue(ScanFileName.base("  ").isEmpty)
  }

  func testStartsAtCameraAndOnlyCompletedCaptureCanPresentSaveOptions() {
    var flow = DocumentScanFlow<String>()
    guard case .camera(let id) = flow else { return XCTFail("Expected camera first") }
    flow.finish(UUID(), pages: "stale", count: 1, maximum: 20, active: true)
    XCTAssertTrue(flow.capturing)
    flow.finish(id, pages: "current", count: 2, maximum: 20, active: true)
    flow.cancel(id)
    guard case .review(let pages) = flow else { return XCTFail("Expected save options") }
    XCTAssertEqual(pages, "current")
  }

  func testCancelClosesAndLateScanDoesNotReopenReview() {
    var flow = DocumentScanFlow<String>()
    guard case .camera(let id) = flow else { return XCTFail("Expected camera first") }
    flow.cancel(id)
    flow.finish(id, pages: "late", count: 1, maximum: 20, active: true)
    guard case .closed = flow else { return XCTFail("Cancelled scan reopened") }
  }

  func testInvalidContextAndExcessPagesDoNotExposeSaveOptions() {
    for count in [0, 21] {
      var flow = DocumentScanFlow<String>()
      guard case .camera(let id) = flow else { return XCTFail("Expected camera first") }
      flow.finish(id, pages: "invalid", count: count, maximum: 20, active: true)
      guard case .problem(.pageCount) = flow else { return XCTFail("Invalid page count") }
    }
    var flow = DocumentScanFlow<String>()
    guard case .camera(let id) = flow else { return XCTFail("Expected camera first") }
    flow.finish(id, pages: "inactive", count: 1, maximum: 20, active: false)
    guard case .closed = flow else { return XCTFail("Inactive scan was retained") }
  }

  func testRetryRejectsTheOldCameraCallbacks() {
    var flow = DocumentScanFlow<String>()
    guard case .camera(let id) = flow else { return XCTFail("Expected camera first") }
    flow.fail(id, reason: .failed)
    guard case .problem(.failed) = flow else { return XCTFail("Expected camera failure") }
    flow = .init()
    flow.cancel(id)
    flow.fail(id, reason: .failed)
    XCTAssertTrue(flow.capturing)
  }
}
