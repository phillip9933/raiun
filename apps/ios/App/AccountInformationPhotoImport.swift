import CoreGraphics
import CoreTransferable
import Foundation
import ImageIO
import RaiunCore
import SwiftUI
import UniformTypeIdentifiers

/// Keeps only a bounded, normalized JPEG after the picker-owned file is consumed.
struct AccountInformationPhotoImport: Transferable, Sendable {
  let jpeg: Data

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .image) { received in
      try Task.checkCancellation()
      let source = try readBounded(received.file)
      let jpeg = try normalize(source)
      try Task.checkCancellation()
      return Self(jpeg: jpeg)
    }
  }

  static func readBounded(_ url: URL) throws -> Data {
    guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }
    var bytes = Data()
    while true {
      try Task.checkCancellation()
      guard
        let chunk = try input.read(
          upToCount: min(64 * 1_024, AccountInformationPhotoPolicy.maximumBytes - bytes.count + 1)),
        !chunk.isEmpty
      else { break }
      guard chunk.count <= AccountInformationPhotoPolicy.maximumBytes - bytes.count else {
        throw CocoaError(.fileReadTooLarge)
      }
      bytes.append(chunk)
    }
    guard !bytes.isEmpty else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return bytes
  }

  static func normalize(_ bytes: Data) throws -> Data {
    try Task.checkCancellation()
    guard let format = AccountInformationPhotoPolicy.format(bytes),
      let source = CGImageSourceCreateWithData(
        bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetType(source) as String?
        == (format == .jpeg ? UTType.jpeg.identifier : UTType.png.identifier),
      CGImageSourceGetStatus(source) == .statusComplete,
      CGImageSourceGetCount(source) == 1,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
      AccountInformationPhotoPolicy.admits(width: width, height: height)
    else { throw CocoaError(.fileReadCorruptFile) }
    try Task.checkCancellation()
    let edge = AccountInformationPhotoPolicy.maximumPreviewEdge
    let longEdge = max(width, height)
    let shortEdge = min(width, height)
    let thumbnailEdge = min(longEdge, (longEdge * edge + shortEdge - 1) / shortEdge)
    guard
      let oriented = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: thumbnailEdge,
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary),
      oriented.width > 0, oriented.height > 0,
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let canvas = CGContext(
        data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: edge * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { throw CocoaError(.fileReadCorruptFile) }
    try Task.checkCancellation()
    canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: edge, height: edge))
    canvas.interpolationQuality = .high
    let scale = max(
      CGFloat(edge) / CGFloat(oriented.width), CGFloat(edge) / CGFloat(oriented.height))
    let drawWidth = CGFloat(oriented.width) * scale
    let drawHeight = CGFloat(oriented.height) * scale
    canvas.draw(
      oriented,
      in: CGRect(
        x: (CGFloat(edge) - drawWidth) / 2, y: (CGFloat(edge) - drawHeight) / 2,
        width: drawWidth, height: drawHeight))
    guard let bitmap = canvas.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
    try Task.checkCancellation()
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(
      destination, bitmap,
      [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination),
      (1...AccountInformationPhotoPolicy.maximumBytes)
        .contains(output.length)
    else { throw CocoaError(.fileWriteUnknown) }
    try Task.checkCancellation()
    return output as Data
  }
}
