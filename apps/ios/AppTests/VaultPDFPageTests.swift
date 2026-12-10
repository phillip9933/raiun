#if RAIUN_VAULT_LINKED
  import CoreFoundation
  import CoreGraphics
  import Foundation
  import XCTest

  @testable import Raiun

  final class VaultPDFPageTests: XCTestCase {
    func testRendersSelectedPageToIndependentBoundedBitmap() throws {
      let source = try makePDF(pageCount: 2)
      let mutableSource = NSMutableData(data: source)
      let result = try XCTUnwrap(
        VaultPDFPage.renderPDFData(mutableSource as CFData, pageNumber: 2))

      XCTAssertEqual(result.pageCount, 2)
      XCTAssertGreaterThanOrEqual(result.bitmap.width, 1)
      XCTAssertGreaterThanOrEqual(result.bitmap.height, 1)
      XCTAssertLessThanOrEqual(result.bitmap.width, 2_048)
      XCTAssertLessThanOrEqual(result.bitmap.height, 2_048)
      XCTAssertLessThanOrEqual(result.bitmap.width * result.bitmap.height, 4_000_000)
      mutableSource.resetBytes(in: NSRange(location: 0, length: mutableSource.length))
      let pixels = try XCTUnwrap(result.bitmap.dataProvider?.data)
      XCTAssertGreaterThan(CFDataGetLength(pixels), 0)
      let pixelBytes = try XCTUnwrap(CFDataGetBytePtr(pixels))
      let center =
        (result.bitmap.height / 2) * result.bitmap.bytesPerRow
        + (result.bitmap.width / 2) * 4
      XCTAssertGreaterThan(pixelBytes[center], pixelBytes[center + 1])
      XCTAssertGreaterThan(pixelBytes[center], pixelBytes[center + 2])
    }

    func testRejectsNonPDFMalformedAndOversizedInputs() throws {
      let nonPDF = Data("nope!".utf8) as CFData
      XCTAssertNil(VaultPDFPage.renderPDFData(nonPDF, pageNumber: 1))

      let malformed = Data("%PDF-1.7 broken".utf8) as CFData
      XCTAssertNil(VaultPDFPage.renderPDFData(malformed, pageNumber: 1))

      let oversized = Data("%PDF-1.7".utf8) + Data(repeating: 0, count: 131_073)
      XCTAssertNil(VaultPDFPage.renderPDFData(oversized as CFData, pageNumber: 1))
    }

    func testRejectsPageOutsideDocumentAndExcessivePageCount() throws {
      let twoPages = try makePDF(pageCount: 2)
      XCTAssertNil(VaultPDFPage.renderPDFData(twoPages as CFData, pageNumber: 0))
      XCTAssertNil(VaultPDFPage.renderPDFData(twoPages as CFData, pageNumber: 3))

      let tooManyPages = try makePDF(pageCount: 101)
      XCTAssertNil(VaultPDFPage.renderPDFData(tooManyPages as CFData, pageNumber: 1))
    }

    func testRejectsEncryptedPDFWithoutRequestingPassword() throws {
      let encrypted = try makePDF(pageCount: 1, encrypted: true)
      XCTAssertNil(VaultPDFPage.renderPDFData(encrypted as CFData, pageNumber: 1))
    }

    func testRejectsPageWithUnreasonableDimensions() throws {
      let oversizedPage = try makePDF(pageCount: 1, pageSize: CGSize(width: 14_401, height: 800))
      XCTAssertNil(VaultPDFPage.renderPDFData(oversizedPage as CFData, pageNumber: 1))
    }

    private func makePDF(
      pageCount: Int, pageSize: CGSize = CGSize(width: 612, height: 792), encrypted: Bool = false
    ) throws -> Data {
      let output = NSMutableData()
      let consumer = try XCTUnwrap(CGDataConsumer(data: output as CFMutableData))
      var box = CGRect(origin: .zero, size: pageSize)
      var options: [CFString: Any]?
      if encrypted {
        options = [
          kCGPDFContextUserPassword: "synthetic-user",
          kCGPDFContextOwnerPassword: "synthetic-owner",
          kCGPDFContextEncryptionKeyLength: 128,
        ]
      }
      let context = try XCTUnwrap(
        CGContext(consumer: consumer, mediaBox: &box, options: options.map { $0 as CFDictionary }))
      for index in 0..<pageCount {
        context.beginPDFPage(nil)
        context.setFillColor(
          index.isMultiple(of: 2)
            ? CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
            : CGColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 30, y: 30, width: pageSize.width - 60, height: pageSize.height - 60))
        context.endPDFPage()
      }
      context.closePDF()
      return output as Data
    }
  }
#endif
