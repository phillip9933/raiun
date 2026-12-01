#if DEBUG
  import Foundation
  import UIKit
  import XCTest

  @testable import Raiun

  @MainActor
  final class SearchNativeFieldProbeTests: XCTestCase {
    func testIdentifierAssociationRejectsMissingAmbiguousAndOversizedBoundaries() {
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
      let boundary = UIView()
      let anchor = UIView()
      let field = UITextField()
      window.addSubview(boundary)
      boundary.addSubview(anchor)
      boundary.addSubview(field)
      XCTAssertEqual(SearchNativeFieldTrace.resolve(anchor).status, "unavailable")
      field.accessibilityIdentifier = "search.account.query"
      XCTAssertTrue(SearchNativeFieldTrace.resolve(anchor).field === field)
      let duplicate = UITextField()
      duplicate.accessibilityIdentifier = "search.account.query"
      boundary.addSubview(duplicate)
      XCTAssertEqual(SearchNativeFieldTrace.resolve(anchor).status, "ambiguous")
      duplicate.removeFromSuperview()
      field.accessibilityIdentifier = nil
      boundary.accessibilityIdentifier = "search.account.query"
      XCTAssertTrue(SearchNativeFieldTrace.resolve(anchor).field === field)
      for _ in 0..<257 { boundary.addSubview(UIView()) }
      XCTAssertEqual(SearchNativeFieldTrace.resolve(anchor).status, "scan-limit")
    }

    func testLayoutsStayInMemoryUntilBoundedCheckpointAndPreserveNumericMetrics() throws {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      let file = directory.appendingPathComponent("searchNativeField.json")
      addTeardownBlock { try FileManager.default.removeItem(at: directory) }
      let trace = SearchNativeFieldTrace(destination: file)
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
      let boundary = UIView()
      let anchor = UIView()
      let field = UITextField(frame: CGRect(x: 10, y: 20, width: 300, height: 80))
      field.accessibilityIdentifier = "search.account.query"
      let font = UIFont.preferredFont(forTextStyle: .body)
      field.font = font
      window.addSubview(boundary)
      boundary.addSubview(anchor)
      boundary.addSubview(field)
      trace.anchor = anchor
      trace.swiftUICategory = "accessibility5"
      for value in 0..<140 {
        field.frame.origin.y = CGFloat(value)
        trace.capture(.layout)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
      trace.checkpoint(.keyboardHidden)
      let data = try Data(contentsOf: file)
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let events = try XCTUnwrap(payload["events"] as? [[String: Any]])
      let sample = try XCTUnwrap(events.first?["sample"] as? [String: Any])
      XCTAssertEqual(events.count, 128)
      XCTAssertEqual(payload["atEventLimit"] as? Bool, true)
      XCTAssertEqual(payload["trailingLayoutMayBeMissing"] as? Bool, true)
      XCTAssertEqual(sample["status"] as? String, "matched")
      XCTAssertEqual((sample["fontMetrics"] as? [Double])?.first, Double(font.pointSize))
      XCTAssertNotNil(sample["intrinsicSize"])
      XCTAssertLessThanOrEqual(data.count, 128 * 1_024)
      trace.checkpoint(.disappeared)
      XCTAssertEqual(try Data(contentsOf: file), data)
    }
  }
#endif
