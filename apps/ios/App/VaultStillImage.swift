#if RAIUN_VAULT_LINKED
  import CoreGraphics
  import Foundation
  import ImageIO
  import UniformTypeIdentifiers

  /// Immutable preview pixels rendered into storage independent of the decoder input.
  struct VaultStillImage: @unchecked Sendable {
    enum Format: Sendable {
      case jpeg, png

      init?(fileName: String) {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": self = .jpeg
        case "png": self = .png
        default: return nil
        }
      }

      var identifier: String {
        switch self {
        case .jpeg: UTType.jpeg.identifier
        case .png: UTType.png.identifier
        }
      }
    }

    private static let maximumInputBytes = VaultCodecOwner.maximumMediaBytes
    private static let maximumSourceEdge = 4_096
    private static let maximumSourcePixels = 8_388_608
    private static let maximumPreviewEdge = 512

    let bitmap: CGImage

    static func render(
      _ content: borrowing VaultContentBytes, format: Format
    ) throws -> Self {
      guard (4...maximumInputBytes).contains(content.count),
        matchesContainer(content, format: format),
        let bitmap = content.withBorrowedImageData({ independentBitmap($0, format: format) })
      else { throw VaultCodecError.invalidContent }
      try Task.checkCancellation()
      return Self(bitmap: bitmap)
    }

    private static func matchesContainer(
      _ content: borrowing VaultContentBytes, format: Format
    ) -> Bool {
      switch format {
      case .jpeg:
        let end = content.count - 2
        return content[0] == 0xff && content[1] == 0xd8
          && content[end] == 0xff && content[end + 1] == 0xd9
      case .png:
        return isSingleFramePNG(content)
      }
    }

    private static func isSingleFramePNG(_ content: borrowing VaultContentBytes) -> Bool {
      let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
      guard content.count >= signature.count else { return false }
      for index in signature.indices where content[index] != signature[index] { return false }
      var offset = signature.count
      while content.count - offset >= 12 {
        let size = Int(readPNGWord(content, at: offset))
        guard size <= content.count - offset - 12 else { return false }
        switch readPNGWord(content, at: offset + 4) {
        // Reject APNG even if the native decoder reports only its fallback image.
        case 0x6163_544c, 0x6663_544c, 0x6664_4154:  // acTL, fcTL, fdAT
          return false
        case 0x4945_4e44:  // IEND
          return size == 0 && offset + 12 == content.count
        default:
          offset += size + 12
        }
      }
      return false
    }

    private static func readPNGWord(
      _ content: borrowing VaultContentBytes, at offset: Int
    ) -> UInt32 {
      (UInt32(content[offset]) << 24) | (UInt32(content[offset + 1]) << 16)
        | (UInt32(content[offset + 2]) << 8) | UInt32(content[offset + 3])
    }

    private static func independentBitmap(_ bytes: CFData, format: Format) -> CGImage? {
      guard !Task.isCancelled,
        let source = CGImageSourceCreateWithData(
          bytes, [kCGImageSourceShouldCache: false] as CFDictionary),
        CGImageSourceGetType(source) as String? == format.identifier,
        CGImageSourceGetStatus(source) == .statusComplete,
        CGImageSourceGetCount(source) == 1,
        CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        (1...maximumSourceEdge).contains(width), (1...maximumSourceEdge).contains(height),
        width * height <= maximumSourcePixels,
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
#endif
