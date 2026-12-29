#if RAIUN_VAULT_LINKED
  import CoreGraphics
  import Foundation
  import ImageIO
  import RaiunCore
  import UniformTypeIdentifiers

  /// Immutable preview pixels rendered into storage independent of the decoder input.
  struct VaultStillImage: @unchecked Sendable {
    private static let maximumPreviewEdge = 512

    let bitmap: CGImage

    static func render(
      _ content: borrowing VaultContentBytes, format: EncryptedStillImageFormat
    ) throws -> Self {
      try Task.checkCancellation()
      let bitmap =
        format.matchesStillImageContainer(content)
        ? content.withBorrowedImageData({ independentBitmap($0, format: format) }) : nil
      try Task.checkCancellation()
      guard let bitmap else { throw VaultCodecError.invalidContent }
      return Self(bitmap: bitmap)
    }

    private static func independentBitmap(
      _ bytes: CFData, format: EncryptedStillImageFormat
    ) -> CGImage? {
      guard !Task.isCancelled,
        let source = CGImageSourceCreateWithData(
          bytes, [kCGImageSourceShouldCache: false] as CFDictionary),
        let type = CGImageSourceGetType(source) as String?,
        format.matchesDecodedType(type),
        CGImageSourceGetStatus(source) == .statusComplete,
        CGImageSourceGetCount(source) == 1,
        CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        format.admitsSource(width: width, height: height),
        !Task.isCancelled,
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(
          source, 0,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPreviewEdge,
            kCGImageSourceShouldCacheImmediately: true,
          ] as CFDictionary),
        (1...maximumPreviewEdge).contains(thumbnail.width),
        (1...maximumPreviewEdge).contains(thumbnail.height),
        !Task.isCancelled,
        let canvas = CGContext(
          data: nil, width: thumbnail.width, height: thumbnail.height, bitsPerComponent: 8,
          bytesPerRow: thumbnail.width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return nil }
      canvas.draw(
        thumbnail,
        in: CGRect(x: 0, y: 0, width: CGFloat(thumbnail.width), height: CGFloat(thumbnail.height)))
      return canvas.makeImage()
    }
  }

  extension EncryptedStillImageFormat {
    fileprivate func matchesDecodedType(_ identifier: String) -> Bool {
      switch self {
      case .jpeg: identifier == UTType.jpeg.identifier
      case .png: identifier == UTType.png.identifier
      case .heic: identifier == UTType.heic.identifier || identifier == UTType.heif.identifier
      case .webP: identifier == UTType.webP.identifier
      }
    }
  }
#endif
