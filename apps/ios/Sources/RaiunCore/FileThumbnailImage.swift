import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Interprets only small server images. An animated GIF contributes its first
/// frame. A failed preview does not cause a download of the original resource.
public enum FileThumbnailImage {
  // OpenCloud's built-in generator defaults to at most 100 animation frames.
  private static let maximumGIFFrames = 100

  public static func decode(_ bytes: Data) -> CGImage? {
    decode(
      bytes,
      types: [
        UTType.jpeg.identifier, UTType.png.identifier, UTType.heic.identifier,
        UTType.webP.identifier, UTType.gif.identifier,
      ], admits: admitsThumbnail)
  }

  public static func decodeDrawingPreview(_ bytes: Data) -> CGImage? {
    guard bytes.count <= FileThumbnailClient.maximumBytes,
      let format = AccountInformationPhotoPolicy.format(bytes)
    else { return nil }
    let type = format == .jpeg ? UTType.jpeg.identifier : UTType.png.identifier
    return decode(bytes, types: [type], admits: admitsThumbnail)
  }

  private static func admitsThumbnail(_ width: Int, _ height: Int) -> Bool {
    (1...FileThumbnailClient.maximumDimension).contains(width)
      && (1...FileThumbnailClient.maximumDimension).contains(height)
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
      let rawType = CGImageSourceGetType(context),
      types.contains(rawType as String),
      hasSupportedFrames(context, type: rawType as String, bytes: bytes, admits: admits),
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

  private static func hasSupportedFrames(
    _ source: CGImageSource, type: String, bytes: Data, admits: (Int, Int) -> Bool
  ) -> Bool {
    let frames = CGImageSourceGetCount(source)
    if type == UTType.gif.identifier {
      // A small frame can still be placed onto a large GIF logical screen.
      guard (1...maximumGIFFrames).contains(frames), bytes.count >= 10,
        CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
      else { return false }
      let dimensions = Array(bytes.dropFirst(6).prefix(4))
      let width = Int(dimensions[0]) | (Int(dimensions[1]) << 8)
      let height = Int(dimensions[2]) | (Int(dimensions[3]) << 8)
      return admits(width, height)
    }
    return frames == 1
  }
}
