import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Raiun

@MainActor
final class ScanEncoderTests: XCTestCase {
  private enum Denied: Error { case closed }
  private enum Color: Equatable { case red, green, blue, yellow, other }

  func testJPEGNormalizesAllOrientationsAndImageScaleIntoActualPixels() async throws {
    let source = try XCTUnwrap(quadrants(width: 80, height: 40).cgImage)
    let cases: [(UIImage.Orientation, [Color])] = [
      (.up, [.red, .green, .blue, .yellow]),
      (.upMirrored, [.green, .red, .yellow, .blue]),
      (.down, [.yellow, .blue, .green, .red]),
      (.downMirrored, [.blue, .yellow, .red, .green]),
      (.left, [.green, .yellow, .red, .blue]),
      (.right, [.blue, .red, .yellow, .green]),
      (.leftMirrored, [.red, .blue, .green, .yellow]),
      (.rightMirrored, [.yellow, .green, .blue, .red]),
    ]
    for (orientation, expected) in cases {
      let image = UIImage(cgImage: source, scale: 2, orientation: orientation)
      let scan = try await ScanEncoder.encode(
        format: .jpeg, pageCount: 1, pageAt: { _ in image }, checkAdmission: {})
      let decoded = try decodeJPEG(scan.data)
      let rotated = [UIImage.Orientation.left, .right, .leftMirrored, .rightMirrored]
        .contains(orientation)
      XCTAssertEqual(decoded.width, rotated ? 40 : 80)
      XCTAssertEqual(decoded.height, rotated ? 80 : 40)
      XCTAssertEqual(try corners(decoded), expected)
      XCTAssertEqual(UIImage(data: scan.data)?.imageOrientation, .up)
      XCTAssertEqual(scan.format, .jpeg)
      XCTAssertEqual(scan.pageCount, 1)
      XCTAssertEqual(scan.format.fileExtension, "jpg")
      XCTAssertEqual(scan.format.mimeType, "image/jpeg")
    }
  }

  func testPDFHasSequentialOrientedPagesCorrectAspectAndNoRetainedInputWrappers() async throws {
    let source = try XCTUnwrap(quadrants(width: 80, height: 40).cgImage)
    var requested: [Int] = []
    weak var first: UIImage?
    let scan = try await ScanEncoder.encode(
      format: .pdf, pageCount: 2,
      pageAt: { index in
        requested.append(index)
        if index == 0 {
          let image = UIImage(cgImage: source, scale: 1, orientation: .right)
          first = image
          return image
        }
        XCTAssertNil(
          first, "The encoder must release the previous UIImage before requesting a page")
        return self.quadrants(width: 40, height: 100)
      }, checkAdmission: {})
    XCTAssertEqual(requested, [0, 1])
    XCTAssertNil(first)
    let document = try pdf(scan.data)
    XCTAssertEqual(document.numberOfPages, 2)
    let one = try XCTUnwrap(document.page(at: 1))
    let two = try XCTUnwrap(document.page(at: 2))
    XCTAssertEqual(one.getBoxRect(.mediaBox).width, 40 * 72.0 / 300.0, accuracy: 0.01)
    XCTAssertEqual(one.getBoxRect(.mediaBox).height, 80 * 72.0 / 300.0, accuracy: 0.01)
    XCTAssertEqual(two.getBoxRect(.mediaBox).height, 100 * 72.0 / 300.0, accuracy: 0.01)
    XCTAssertEqual(try corners(render(one, width: 40, height: 80)), [.blue, .red, .yellow, .green])
    XCTAssertEqual(
      try corners(render(two, width: 40, height: 100)), [.red, .green, .blue, .yellow])
    XCTAssertEqual(scan.format.fileExtension, "pdf")
    XCTAssertEqual(scan.format.mimeType, "application/pdf")
    XCTAssertEqual(scan.pageCount, 2)
  }

  func testJPEGBatchKeepsOrderAndRefusesEitherByteLimit() async throws {
    let first = quadrants(width: 30, height: 40)
    let second = quadrants(width: 50, height: 60)
    let original = try XCTUnwrap(first.pngData())
    let pages = try await ScanEncoder.encodeJPEGBatch(
      pageCount: 2, pageAt: { $0 == 0 ? first : second }, checkAdmission: {})
    XCTAssertEqual(try pages.map { try decodeJPEG($0).width }, [30, 50])
    XCTAssertEqual(first.pngData(), original)
    await expect(.outputTooLarge) {
      try await ScanEncoder.encodeJPEGBatch(
        pageCount: 2, maximumPageBytes: 1,
        pageAt: { $0 == 0 ? first : second }, checkAdmission: {})
    }
    await expect(.outputTooLarge) {
      try await ScanEncoder.encodeJPEGBatch(
        pageCount: 2, maximumBatchBytes: pages[0].count + pages[1].count - 1,
        pageAt: { $0 == 0 ? first : second }, checkAdmission: {})
    }
  }

  func testJPEGBatchChecksCountAndRevocationBeforeRequestingAnotherPage() async {
    for count in [0, ScanEncoder.maximumPageCount + 1] {
      await expect(.pageCount) {
        try await ScanEncoder.encodeJPEGBatch(
          pageCount: count,
          pageAt: { _ in
            XCTFail("Page provider called for an invalid count")
            return UIImage()
          }, checkAdmission: {})
      }
    }
    var requested: [Int] = []
    do {
      _ = try await ScanEncoder.encodeJPEGBatch(
        pageCount: 3,
        pageAt: { index in
          requested.append(index)
          return self.quadrants(width: 30, height: 40)
        },
        checkAdmission: {
          if requested.count > 1 { throw CancellationError() }
        })
      XCTFail("Revoked scan returned a batch")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    XCTAssertEqual(requested, [0, 1])
  }

  func testJPEGBatchSharesTheRenderedBudgetAndRejectsMissingImages() async {
    let image = quadrants(width: 2048, height: 2048)
    var requested: [Int] = []
    await expect(.pixelBudget) {
      try await ScanEncoder.encodeJPEGBatch(
        pageCount: ScanEncoder.maximumPageCount,
        pageAt: { index in
          requested.append(index)
          return image
        }, checkAdmission: {})
    }
    XCTAssertEqual(requested, Array(0..<16))
    await expect(.pageUnavailable) {
      try await ScanEncoder.encodeJPEGBatch(
        pageCount: 2,
        pageAt: { index in
          if index == 1 { throw Denied.closed }
          return image
        }, checkAdmission: {})
    }
  }

  func testPageAndOutputAdmissionRefusesBeforeRequestingAnyImage() async {
    var calls = 0
    let provider: @MainActor (Int) throws -> UIImage = { _ in
      calls += 1
      return UIImage()
    }
    for count in [0, -1, ScanEncoder.maximumPageCount + 1] {
      await expect(.pageCount) {
        try await ScanEncoder.encode(
          format: .pdf, pageCount: count, pageAt: provider, checkAdmission: {})
      }
    }
    await expect(.jpegRequiresOnePage) {
      try await ScanEncoder.encode(
        format: .jpeg, pageCount: 2, pageAt: provider, checkAdmission: {})
    }
    for limit in [0, -1, ScanEncoder.maximumOutputBytes + 1] {
      await expect(.outputLimit) {
        try await ScanEncoder.encode(
          format: .pdf, pageCount: 1, maximumBytes: limit, pageAt: provider, checkAdmission: {})
      }
    }
    XCTAssertEqual(calls, 0)
  }

  func testDimensionsAreBoundedBeforeRasterAndDownsamplingPreservesAspect() async throws {
    let tooWide = quadrants(width: ScanEncoder.maximumSourceDimension + 1, height: 1)
    XCTAssertEqual(tooWide.cgImage?.width, ScanEncoder.maximumSourceDimension + 1)
    await expect(.imageTooLarge) {
      try await ScanEncoder.encode(
        format: .jpeg, pageCount: 1, pageAt: { _ in tooWide }, checkAdmission: {})
    }
    await expect(.unsupportedImage) {
      try await ScanEncoder.encode(
        format: .jpeg, pageCount: 1, pageAt: { _ in UIImage() }, checkAdmission: {})
    }
    let image = quadrants(width: 4096, height: 1024)
    let scan = try await ScanEncoder.encode(
      format: .jpeg, pageCount: 1, pageAt: { _ in image }, checkAdmission: {})
    let result = try decodeJPEG(scan.data)
    XCTAssertEqual(result.width, ScanEncoder.maximumRenderedDimension)
    XCTAssertEqual(result.height, 512)
    XCTAssertEqual(try corners(result), [.red, .green, .blue, .yellow])
  }

  func testBothFormatsRefuseConsumerOverflowWithoutReturningPartialBytes() async {
    let image = quadrants(width: 80, height: 40)
    for format in ScanFormat.allCases {
      await expect(.outputTooLarge) {
        try await ScanEncoder.encode(
          format: format, pageCount: 1, maximumBytes: 1,
          pageAt: { _ in image }, checkAdmission: {})
      }
    }
  }

  func testAggregateRasterBudgetStopsBeforeRenderingAllAdmittedPages() async {
    let image = quadrants(width: 2048, height: 2048)
    var requested: [Int] = []
    await expect(.pixelBudget) {
      try await ScanEncoder.encode(
        format: .pdf, pageCount: ScanEncoder.maximumPageCount,
        pageAt: { index in
          requested.append(index)
          return image
        }, checkAdmission: {})
    }
    XCTAssertEqual(requested, Array(0..<16))
  }

  func testRevokedAdmissionAndProviderFailureNeverReturnAnArtifact() async throws {
    var calls = 0
    do {
      _ = try await ScanEncoder.encode(
        format: .pdf, pageCount: 1,
        pageAt: { _ in
          calls += 1
          return UIImage()
        },
        checkAdmission: { throw Denied.closed })
      XCTFail("An admission error must be preserved")
    } catch Denied.closed {}
    XCTAssertEqual(calls, 0)
    var current = true
    let image = quadrants(width: 20, height: 20)
    do {
      _ = try await ScanEncoder.encode(
        format: .pdf, pageCount: 2,
        pageAt: { _ in
          current = false
          calls += 1
          return image
        },
        checkAdmission: { if !current { throw Denied.closed } })
      XCTFail("A page returned after revocation must not become an artifact")
    } catch Denied.closed {}
    XCTAssertEqual(calls, 1)
    var pages: [Int] = []
    await expect(.pageUnavailable) {
      try await ScanEncoder.encode(
        format: .pdf, pageCount: 3,
        pageAt: { index in
          pages.append(index)
          if index == 1 {
            throw NSError(
              domain: "synthetic", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "private provider detail"])
          }
          return image
        }, checkAdmission: {})
    }
    XCTAssertEqual(pages, [0, 1])
  }

  func testPreCancelledTaskDoesNotRequestAnImage() async {
    let task = Task { @MainActor in
      try await ScanEncoder.encode(
        format: .pdf, pageCount: 1,
        pageAt: { _ in
          XCTFail("Pre-cancelled work must not request an image")
          return UIImage()
        }, checkAdmission: {})
    }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Pre-cancelled work must not produce bytes")
    } catch is CancellationError {} catch { XCTFail("Expected cancellation") }
  }

  func testJPEGReencodingDoesNotCopyOriginalGPSOrDescriptions() async throws {
    // A synthetic 8×8 JPEG with GPS coordinates, an EXIF comment, and TIFF Artist (tag 315).
    // ImageIO may omit the ASCII tags on read. Check the source payloads directly.
    let originalData = try XCTUnwrap(
      Data(
        base64Encoded: """
          /9j/4AAQSkZJRgABAQAAAQABAAD/4QDwRXhpZgAATU0AKgAAAAgAAwE7AAIAAAAQAAAAModpAAQAAAAB
          AAAAQoglAAQAAAABAAAAdgAAAABzeW50aGV0aWMgb3duZXIAAAGShgABAAAAIQAAAFQAAAAAQVNDSUkA
          AABzeW50aGV0aWMgcHJpdmF0ZSBjb21tZW50AAAFAAAAAQAAAAQCAwAAAAEAAgAAAAJOAAAAAAIABQAA
          AAMAAAC4AAMAAgAAAAJFAAAAAAQABQAAAAMAAADQAAAAAAAAAAwAAAABAAAAAAAAAAEAAAAAAAAAAQAA
          ABQAAAABAAAAAAAAAAEAAAAAAAAAAf/bAEMACAYGBwYFCAcHBwkJCAoMFA0MCwsMGRITDxQdGh8eHRoc
          HCAkLicgIiwjHBwoNyksMDE0NDQfJzk9ODI8LjM0Mv/AAAsIAAgACAEBEQD/xAAfAAABBQEBAQEBAQAA
          AAAAAAAAAQIDBAUGBwgJCgv/xAC1EAACAQMDAgQDBQUEBAAAAX0BAgMABBEFEiExQQYTUWEHInEUMoGR
          oQgjQrHBFVLR8CQzYnKCCQoWFxgZGiUmJygpKjQ1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpz
          dHV2d3h5eoOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna
          4eLj5OXm5+jp6vHy8/T19vf4+fr/2gAIAQEAAD8AK//Z
          """, options: .ignoreUnknownCharacters))
    let artist = Data("synthetic owner".utf8)
    let comment = Data("synthetic private comment".utf8)
    let properties = try jpegProperties(originalData)
    XCTAssertNotNil(properties[kCGImagePropertyGPSDictionary as String])
    XCTAssertNotNil(originalData.range(of: comment))
    XCTAssertNotNil(originalData.range(of: artist))
    let page = try XCTUnwrap(UIImage(data: originalData))
    let scan = try await ScanEncoder.encode(
      format: .jpeg, pageCount: 1, pageAt: { _ in page }, checkAdmission: {})
    let result = try jpegProperties(scan.data)
    XCTAssertNil(result[kCGImagePropertyGPSDictionary as String])
    XCTAssertNil(
      (result[kCGImagePropertyExifDictionary as String] as? [String: Any])?[
        kCGImagePropertyExifUserComment as String])
    XCTAssertNil(
      (result[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[
        kCGImagePropertyTIFFArtist as String])
    XCTAssertNil(scan.data.range(of: artist))
    XCTAssertNil(scan.data.range(of: comment))
    XCTAssertNotEqual(scan.data, originalData)
  }

  private func expect<Result>(
    _ expected: ScanEncodingError, operation: @MainActor () async throws -> Result
  ) async {
    do {
      _ = try await operation()
      XCTFail("Expected scan encoding refusal")
    } catch {
      XCTAssertEqual(error as? ScanEncodingError, expected)
    }
  }

  private func quadrants(width: Int, height: Int) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let size = CGSize(width: CGFloat(width), height: CGFloat(height))
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      let colors: [UIColor] = [.red, .green, .blue, .yellow]
      for index in 0..<4 {
        context.cgContext.setFillColor(colors[index].cgColor)
        context.cgContext.fill(
          CGRect(
            x: CGFloat(index % 2) * size.width / 2, y: CGFloat(index / 2) * size.height / 2,
            width: size.width / 2, height: size.height / 2))
      }
    }
  }

  private func decodeJPEG(_ data: Data) throws -> CGImage {
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let type = try XCTUnwrap(CGImageSourceGetType(source))
    XCTAssertEqual(type as String, UTType.jpeg.identifier)
    XCTAssertEqual(CGImageSourceGetCount(source), 1)
    return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
  }

  private func jpegProperties(_ data: Data) throws -> [String: Any] {
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
  }

  private func pdf(_ data: Data) throws -> CGPDFDocument {
    let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
    return try XCTUnwrap(CGPDFDocument(provider))
  }

  private func render(_ page: CGPDFPage, width: Int, height: Int) throws -> CGImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let size = CGSize(width: CGFloat(width), height: CGFloat(height))
    let bounds = page.getBoxRect(.mediaBox)
    let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
      renderer.cgContext.translateBy(x: 0, y: size.height)
      renderer.cgContext.scaleBy(x: size.width / bounds.width, y: -size.height / bounds.height)
      renderer.cgContext.drawPDFPage(page)
    }
    return try XCTUnwrap(image.cgImage)
  }

  private func corners(_ image: CGImage) throws -> [Color] {
    var result: [Color] = []
    for (x, y) in [(1, 1), (3, 1), (1, 3), (3, 3)] {
      let crop = try XCTUnwrap(
        image.cropping(
          to: CGRect(
            x: CGFloat(image.width * x / 4), y: CGFloat(image.height * y / 4), width: 1, height: 1))
      )
      var pixel = [UInt8](repeating: 0, count: 4)
      try pixel.withUnsafeMutableBytes { bytes in
        let context = try XCTUnwrap(
          CGContext(
            data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
              | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      }
      if pixel[0] > 170, pixel[1] < 90, pixel[2] < 90 {
        result.append(.red)
      } else if pixel[0] < 90, pixel[1] > 170, pixel[2] < 90 {
        result.append(.green)
      } else if pixel[0] < 90, pixel[1] < 90, pixel[2] > 170 {
        result.append(.blue)
      } else if pixel[0] > 170, pixel[1] > 170, pixel[2] < 90 {
        result.append(.yellow)
      } else {
        result.append(.other)
      }
    }
    return result
  }
}
