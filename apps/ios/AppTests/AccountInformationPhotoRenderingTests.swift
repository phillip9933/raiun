import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import Raiun

final class AccountInformationPhotoRenderingTests: XCTestCase {
  func testSupportedStillSourcesAreDownsampledIntoIndependentPixels() throws {
    for type in [UTType.jpeg, .png] {
      let bytes = try image(type: type, width: 512, height: 320)
      let photo = try XCTUnwrap(AccountInformationPhoto.render(bytes))
      XCTAssertEqual(photo.bitmap.width, 256)
      XCTAssertEqual(photo.bitmap.height, 160)
    }
  }

  func testUnsupportedTruncatedAndOversizedDimensionImagesKeepMonogram() throws {
    XCTAssertNil(try AccountInformationPhoto.render(Data("not an image".utf8)))
    let oversized = try image(type: .png, width: 8193, height: 1)
    XCTAssertNil(try AccountInformationPhoto.render(oversized))
    var truncated = try image(type: .jpeg, width: 2, height: 2)
    truncated.removeLast(8)
    XCTAssertNil(try AccountInformationPhoto.render(truncated))
  }

  private func image(type: UTType, width: Int, height: Int) throws -> Data {
    let canvas = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let bitmap = try XCTUnwrap(canvas.makeImage())
    let data = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, bitmap, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return data as Data
  }
}
