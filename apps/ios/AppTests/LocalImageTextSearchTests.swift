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
    let bytes = try XCTUnwrap(Self.invoice().jpegData(compressionQuality: 0.9))
    var budget = LocalImageTextSearch.Budget()
    try budget.reserve(bytes: Int64(bytes.count))
    let prepared = try LocalImageTextSearch.prepare(bytes, format: .jpeg, budget: &budget)

    let matched = try await LocalImageTextSearch.contains(
      "invoice", in: prepared.image, deadline: prepared.deadline, requireScope: {})

    XCTAssertTrue(matched)
  }

  @MainActor
  func testRecognizesJapaneseInvoiceTitle() async throws {
    let bytes = try XCTUnwrap(Self.invoice(title: "請求書 1042").pngData())
    var budget = LocalImageTextSearch.Budget()
    try budget.reserve(bytes: Int64(bytes.count))
    let prepared = try LocalImageTextSearch.prepare(bytes, format: .png, budget: &budget)

    let matched = try await LocalImageTextSearch.contains(
      "請求書", in: prepared.image, deadline: prepared.deadline, requireScope: {})

    XCTAssertTrue(matched)
  }

  @MainActor
  func testImageSourceMustMatchTheListedFormatBeforeRecognition() throws {
    let png = try XCTUnwrap(Self.invoice().pngData())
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
    assertLimit { try bytes.reserve(bytes: LocalImageTextSearch.maximumSourceBytes + 1) }
    for _ in 0..<4 { try bytes.reserve(bytes: LocalImageTextSearch.maximumSourceBytes) }
    assertLimit { try bytes.reserve(bytes: 1) }

    var pdfBytes = LocalImageTextSearch.Budget()
    assertLimit {
      try pdfBytes.reserve(bytes: LocalPDFTextSearch.maximumSourceBytes + 1, source: .pdf)
    }
    try pdfBytes.reserve(bytes: LocalPDFTextSearch.maximumSourceBytes, source: .pdf)
    assertLimit { try pdfBytes.reserve(bytes: 1) }

    var mixed = LocalImageTextSearch.Budget()
    try mixed.reserve(bytes: LocalImageTextSearch.maximumSourceBytes)
    assertLimit { try mixed.reserve(bytes: LocalPDFTextSearch.maximumSourceBytes, source: .pdf) }
    try mixed.reserve(
      bytes: LocalPDFTextSearch.maximumSourceBytes - LocalImageTextSearch.maximumSourceBytes,
      source: .pdf)

    var pixels = LocalImageTextSearch.Budget()
    try pixels.reserve(bytes: 1)
    assertLimit { _ = try pixels.reserve(pixels: LocalImageTextSearch.maximumImagePixels + 1) }
    for _ in 0..<2 { _ = try pixels.reserve(pixels: LocalImageTextSearch.maximumImagePixels) }
    assertLimit { _ = try pixels.reserve(pixels: LocalImageTextSearch.maximumImagePixels) }
  }

  @MainActor
  func testPDFRejectsEncryptedMalformedOversizeAndInvalidGeometry() async throws {
    let oversized = try Self.makePDF(pageCount: LocalPDFTextSearch.maximumPages + 1)
    let encrypted = try Self.makePDF(pageCount: 1, encrypted: true)
    let hugePage = try Self.makePDF(pageCount: 1, pageSize: CGSize(width: 20_000, height: 400))
    for bytes in [encrypted, Data("not a PDF".utf8), hugePage, oversized] {
      var budget = LocalImageTextSearch.Budget()
      try budget.reserve(bytes: Int64(bytes.count), source: .pdf)
      do {
        _ = try await LocalPDFTextSearch.contains(
          "invoice", in: bytes, budget: &budget, requireCurrent: {})
        XCTFail("An unsupported PDF was scanned")
      } catch LocalPDFTextSearch.Failure.invalidPDF {
        XCTAssertNotEqual(bytes, oversized)
      } catch LocalImageTextSearch.Failure.limitReached {
        XCTAssertEqual(bytes, oversized)
      }
    }
  }

  @MainActor
  func testPDFStopsWhenTheCapturedScopeExpiresBeforeRendering() async throws {
    let bytes = try Self.makePDF(pageCount: 2)
    var budget = LocalImageTextSearch.Budget()
    try budget.reserve(bytes: Int64(bytes.count), source: .pdf)
    var admissions = 0
    do {
      _ = try await LocalPDFTextSearch.contains(
        "invoice", in: bytes, budget: &budget,
        requireCurrent: {
          admissions += 1
          if admissions == 2 { throw CancellationError() }
        })
      XCTFail("A retired PDF search was allowed to publish")
    } catch is CancellationError {
      XCTAssertEqual(admissions, 2)
    }
  }

  @MainActor
  static func makePDF(
    pageCount: Int, pageSize: CGSize = CGSize(width: 1_200, height: 400),
    encrypted: Bool = false, invoiceOnLastPage: Bool = false
  ) throws -> Data {
    let output = NSMutableData()
    let consumer = try XCTUnwrap(CGDataConsumer(data: output as CFMutableData))
    var box = CGRect(origin: .zero, size: pageSize)
    let options: [CFString: Any]? =
      encrypted
      ? [
        kCGPDFContextUserPassword: "synthetic-user",
        kCGPDFContextOwnerPassword: "synthetic-owner",
        kCGPDFContextEncryptionKeyLength: 128,
      ] : nil
    let context = try XCTUnwrap(
      CGContext(consumer: consumer, mediaBox: &box, options.map { $0 as CFDictionary }))
    for page in 1...pageCount {
      context.beginPDFPage(nil)
      context.setFillColor(CGColor(gray: 1, alpha: 1))
      context.fill(box)
      if invoiceOnLastPage, page == pageCount {
        let raster = try XCTUnwrap(Self.invoice().cgImage)
        context.draw(raster, in: box)
      }
      context.endPDFPage()
    }
    context.closePDF()
    return output as Data
  }

  @MainActor
  private static func invoice(title: String = "INVOICE 1042") -> UIImage {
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
