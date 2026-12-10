import CoreGraphics
import Foundation
import ImageIO
import RaiunCore
import UniformTypeIdentifiers
import XCTest

@testable import Raiun

final class AccountInformationPhotoImportTests: XCTestCase {
  func testJPEGAndPNGBecomeMetadataFreeSquareJPEGs() throws {
    for type in [UTType.jpeg, .png] {
      let input = try image(type: type, width: 160, height: 80, metadata: type == .jpeg)
      let output = try AccountInformationPhotoImport.normalize(input)
      let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
      XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
      let properties = try XCTUnwrap(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
      XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 256)
      XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 256)
      let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
      XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
      XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
      let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
      XCTAssertNil(tiff?[kCGImagePropertyTIFFArtist])
      XCTAssertNotEqual(tiff?[kCGImagePropertyTIFFOrientation] as? NSNumber, 6)
      XCTAssertNotEqual(output, input)
    }
  }

  func testTransparentPNGIsCompositedOnWhite() throws {
    let input = try image(type: .png, width: 16, height: 12, transparent: true)
    let output = try AccountInformationPhotoImport.normalize(input)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
    let bitmap = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: bitmap.width, height: bitmap.height, bitsPerComponent: 8,
        bytesPerRow: bitmap.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue))
    context.draw(bitmap, in: CGRect(x: 0, y: 0, width: 256, height: 256))
    let pixels = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
    XCTAssertGreaterThan(pixels[0], 245)
    XCTAssertGreaterThan(pixels[1], 245)
    XCTAssertGreaterThan(pixels[2], 245)
  }

  func testExifOrientationIsAppliedBeforeTheSquareCrop() throws {
    let input = try image(type: .jpeg, width: 160, height: 80, metadata: true, splitRows: true)
    let output = try AccountInformationPhotoImport.normalize(input)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
    let bitmap = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let pixels = try rgbaPixels(bitmap)
    let left = Array(pixels[(128 * 256 + 64) * 4..<(128 * 256 + 64) * 4 + 3])
    let right = Array(pixels[(128 * 256 + 192) * 4..<(128 * 256 + 192) * 4 + 3])
    XCTAssertGreaterThan(abs(Int(left[0]) - Int(right[0])), 80)
    XCTAssertGreaterThan(abs(Int(left[2]) - Int(right[2])), 80)
  }

  func testRejectsUnsupportedCorruptOversizedAndTooLargeImages() throws {
    XCTAssertThrowsError(try AccountInformationPhotoImport.normalize(Data("GIF89a".utf8)))
    var corrupt = try image(type: .jpeg, width: 4, height: 4)
    corrupt.removeLast(2)
    XCTAssertThrowsError(try AccountInformationPhotoImport.normalize(corrupt))
    let oversized = try image(type: .png, width: 8193, height: 1)
    XCTAssertThrowsError(try AccountInformationPhotoImport.normalize(oversized))
    XCTAssertThrowsError(
      try AccountInformationPhotoImport.normalize(
        Data(repeating: 0, count: AccountInformationPhotoPolicy.maximumBytes + 1)))
  }

  func testBoundedFileReadRejectsAnInputAboveTheLimit() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("oversized")
    try Data(repeating: 0, count: AccountInformationPhotoPolicy.maximumBytes + 1).write(to: file)
    XCTAssertThrowsError(try AccountInformationPhotoImport.readBounded(file))
  }

  func testCancellationStopsNormalization() async throws {
    let input = try image(type: .png, width: 16, height: 12)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try AccountInformationPhotoImport.normalize(input)
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled normalization should not return an image.")
    } catch is CancellationError {
      // Expected.
    }
  }

  private func image(
    type: UTType, width: Int, height: Int, transparent: Bool = false, metadata: Bool = false,
    splitRows: Bool = false
  ) throws -> Data {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue))
    context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    if splitRows {
      context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
      context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
      context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
      context.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
    } else if !transparent {
      context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    let bitmap = try XCTUnwrap(context.makeImage())
    let data = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    if metadata {
      let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: 6,
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:11"],
        kCGImagePropertyGPSDictionary: [
          kCGImagePropertyGPSLatitude: 47.0,
          kCGImagePropertyGPSLatitudeRef: "N",
        ],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "private"],
      ]
      CGImageDestinationAddImage(destination, bitmap, properties as CFDictionary)
    } else {
      CGImageDestinationAddImage(destination, bitmap, nil)
    }
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return data as Data
  }

  private func rgbaPixels(_ image: CGImage) throws -> [UInt8] {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let pointer = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
    return Array(UnsafeBufferPointer(start: pointer, count: image.width * image.height * 4))
  }
}
