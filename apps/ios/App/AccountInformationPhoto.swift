import CoreGraphics
import Foundation
import ImageIO
import RaiunCore
import UniformTypeIdentifiers

/// Only the independent, downsampled pixels survive the transient source bytes.
struct AccountInformationPhoto: @unchecked Sendable {
  let bitmap: CGImage

  static func render(_ data: Data) throws -> Self? {
    try Task.checkCancellation()
    guard let format = AccountInformationPhotoPolicy.format(data),
      let source = CGImageSourceCreateWithData(
        data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetType(source) as String?
        == (format == .jpeg ? UTType.jpeg.identifier : UTType.png.identifier),
      CGImageSourceGetStatus(source) == .statusComplete,
      CGImageSourceGetCount(source) == 1,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      AccountInformationPhotoPolicy.admits(width: width, height: height)
    else { return nil }
    try Task.checkCancellation()
    let edge = AccountInformationPhotoPolicy.maximumPreviewEdge
    guard
      let thumbnail = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: edge,
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary),
      (1...edge).contains(thumbnail.width), (1...edge).contains(thumbnail.height),
      let canvas = CGContext(
        data: nil, width: thumbnail.width, height: thumbnail.height, bitsPerComponent: 8,
        bytesPerRow: thumbnail.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { return nil }
    try Task.checkCancellation()
    canvas.draw(
      thumbnail,
      in: CGRect(x: 0, y: 0, width: CGFloat(thumbnail.width), height: CGFloat(thumbnail.height)))
    guard let bitmap = canvas.makeImage() else { return nil }
    try Task.checkCancellation()
    return Self(bitmap: bitmap)
  }
}
