import Foundation

/// Bounds applied before ImageIO is allowed to decode profile pixels.
public enum AccountInformationPhotoPolicy {
  public enum Format: Equatable, Sendable { case jpeg, png }
  public static let maximumBytes = 10 * 1_024 * 1_024
  public static let maximumSourceEdge = 8_192
  public static let maximumSourcePixels = 16_777_216
  public static let maximumPreviewEdge = 256

  public static func admits(width: Int, height: Int) -> Bool {
    (1...maximumSourceEdge).contains(width) && (1...maximumSourceEdge).contains(height)
      && width * height <= maximumSourcePixels
  }

  public static func format(_ data: Data) -> Format? {
    guard (4...maximumBytes).contains(data.count) else { return nil }
    // A bounded copy provides zero-based indexing even for a Data slice.
    let bytes = [UInt8](data)
    if bytes[0] == 0xff, bytes[1] == 0xd8,
      bytes[bytes.count - 2] == 0xff, bytes[bytes.count - 1] == 0xd9
    {
      return .jpeg
    }
    guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return nil }
    var offset = 8
    while bytes.count - offset >= 12 {
      let size = Int(word(bytes, offset))
      guard size <= bytes.count - offset - 12 else { return nil }
      switch word(bytes, offset + 4) {
      case 0x6163_544c, 0x6663_544c, 0x6664_4154: return nil  // APNG control/frame chunks
      case 0x4945_4e44:
        return size == 0 && offset + 12 == bytes.count ? .png : nil
      default: offset += size + 12
      }
    }
    return nil
  }

  private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
      | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
  }
}
