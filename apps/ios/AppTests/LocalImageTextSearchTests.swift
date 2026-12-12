import Foundation
import UIKit
import XCTest

@testable import Raiun

final class LocalImageTextSearchTests: XCTestCase {
  func testScriptPriorityAndSpacesInRecognizedHeadings() {
    XCTAssertEqual(LocalImageTextSearch.recognitionLanguages(for: "請求書 1042").first, "ja-JP")
    XCTAssertEqual(LocalImageTextSearch.recognitionLanguages(for: "サンプル").first, "ja-JP")
    XCTAssertEqual(LocalImageTextSearch.recognitionLanguages(for: "invoice").first, "en-US")
    XCTAssertTrue(LocalImageTextSearch.matches("請 求　書 1042", query: "請求書"))
    XCTAssertTrue(LocalImageTextSearch.matches("INVOICE 1042", query: "invoice"))
    XCTAssertFalse(LocalImageTextSearch.matches("IN VOICE", query: "invoice"))
    XCTAssertFalse(LocalImageTextSearch.matches("請求書 1042", query: "請求書1042"))
    XCTAssertFalse(LocalImageTextSearch.matches("請求書 1042", query: "領収書"))
  }

  @MainActor
  func testRecognizesSyntheticDownloadedInvoice() async throws {
    let bytes = try XCTUnwrap(invoice().jpegData(compressionQuality: 0.9))
    var budget = LocalImageTextSearch.Budget()
    try budget.reserve(bytes: Int64(bytes.count))
    let prepared = try LocalImageTextSearch.prepare(bytes, format: .jpeg, budget: &budget)

    let matched = try await LocalImageTextSearch.contains(
      "invoice", in: prepared.image, deadline: prepared.deadline, requireScope: {})

    XCTAssertTrue(matched)
  }

  @MainActor
  func testRecognizesJapaneseInvoiceTitle() async throws {
    let bytes = try XCTUnwrap(invoice(title: "請求書 1042").pngData())
    var budget = LocalImageTextSearch.Budget()
    try budget.reserve(bytes: Int64(bytes.count))
    let prepared = try LocalImageTextSearch.prepare(bytes, format: .png, budget: &budget)

    let matched = try await LocalImageTextSearch.contains(
      "請求書", in: prepared.image, deadline: prepared.deadline, requireScope: {})

    XCTAssertTrue(matched)
  }

  @MainActor
  func testImageSourceMustMatchTheListedFormatBeforeRecognition() throws {
    let png = try XCTUnwrap(invoice().pngData())
    var budget = LocalImageTextSearch.Budget()
    try budget.reserve(bytes: Int64(png.count))

    XCTAssertThrowsError(try LocalImageTextSearch.prepare(png, format: .jpeg, budget: &budget)) {
      guard case LocalImageTextSearch.Failure.invalidImage = $0 else {
        return XCTFail("Unexpected format error: \($0)")
      }
    }
    let prepared = try LocalImageTextSearch.prepare(png, format: .png, budget: &budget)
    XCTAssertEqual(prepared.image.width, 1_200)
    XCTAssertEqual(prepared.image.height, 400)
  }

  func testBytePixelAndCountBudgetsAreIndependent() throws {
    func assertLimit(_ operation: () throws -> Void) {
      XCTAssertThrowsError(try operation()) {
        guard case LocalImageTextSearch.Failure.limitReached = $0 else {
          return XCTFail("Unexpected budget error: \($0)")
        }
      }
    }

    var count = LocalImageTextSearch.Budget()
    for _ in 0..<8 { try count.reserve(bytes: 1) }
    assertLimit { try count.reserve(bytes: 1) }

    var bytes = LocalImageTextSearch.Budget()
    assertLimit { try bytes.reserve(bytes: LocalImageTextSearch.maximumImageBytes + 1) }
    for _ in 0..<4 { try bytes.reserve(bytes: LocalImageTextSearch.maximumImageBytes) }
    assertLimit { try bytes.reserve(bytes: 1) }

    var pixels = LocalImageTextSearch.Budget()
    try pixels.reserve(bytes: 1)
    assertLimit { _ = try pixels.reserve(pixels: LocalImageTextSearch.maximumImagePixels + 1) }
    for _ in 0..<2 { _ = try pixels.reserve(pixels: LocalImageTextSearch.maximumImagePixels) }
    assertLimit { _ = try pixels.reserve(pixels: LocalImageTextSearch.maximumImagePixels) }
  }

  @MainActor
  private func invoice(title: String = "INVOICE 1042") -> UIImage {
    let area = CGSize(width: 1_200, height: 400)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: area, format: format).image { context in
      context.cgContext.setFillColor(UIColor.white.cgColor)
      context.cgContext.fill(CGRect(origin: .zero, size: area))
      let heading: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: 62, weight: .bold),
        .foregroundColor: UIColor.black,
      ]
      let row: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedSystemFont(ofSize: 48, weight: .medium),
        .foregroundColor: UIColor.black,
      ]
      (title as NSString).draw(at: CGPoint(x: 80, y: 55), withAttributes: heading)
      ("RAIUN SAMPLE ORDER" as NSString).draw(at: CGPoint(x: 80, y: 160), withAttributes: row)
      ("TOTAL USD 120.00" as NSString).draw(at: CGPoint(x: 80, y: 260), withAttributes: row)
    }
  }
}
