import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Interprets only small, single-frame server images. Never renders a document
/// or downloads the original resource when the preview cannot be decoded.
public enum FileThumbnailImage {
  public static func decode(_ bytes: Data) -> CGImage? {
    decode(
      bytes,
      types: [
        UTType.jpeg.identifier, UTType.png.identifier, UTType.heic.identifier,
        UTType.webP.identifier,
      ]
    ) { width, height in
      (1...FileThumbnailClient.maximumDimension).contains(width)
        && (1...FileThumbnailClient.maximumDimension).contains(height)
    }
  }

  /// Downsamples an explicitly opened small shared file without relaxing server thumbnail rules.
  public static func decodeSharedStillImage(_ bytes: Data) -> CGImage? {
    guard bytes.count <= FileThumbnailClient.maximumBytes,
      let format = AccountInformationPhotoPolicy.format(bytes)
    else { return nil }
    let type = format == .jpeg ? UTType.jpeg.identifier : UTType.png.identifier
    return decode(bytes, types: [type], admits: AccountInformationPhotoPolicy.admits)
  }

  private static func decode(
    _ bytes: Data, types: [String], admits: (Int, Int) -> Bool
  ) -> CGImage? {
    guard !bytes.isEmpty, bytes.count <= FileThumbnailClient.maximumBytes,
      let context = CGImageSourceCreateWithData(
        bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(context) == .statusComplete,
      CGImageSourceGetCount(context) == 1,
      let rawType = CGImageSourceGetType(context),
      types.contains(rawType as String),
      let metadata = CGImageSourceCopyPropertiesAtIndex(context, 0, nil) as? [CFString: Any],
      let width = metadata[kCGImagePropertyPixelWidth] as? Int,
      let height = metadata[kCGImagePropertyPixelHeight] as? Int,
      admits(width, height)
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: FileThumbnailClient.maximumDimension,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(context, 0, options as CFDictionary)
  }
}
