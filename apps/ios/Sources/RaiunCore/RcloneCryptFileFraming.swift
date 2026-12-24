import Foundation

public enum RcloneCryptFramingError: Error, Equatable, Sendable {
  case invalidHeaderLength, badMagic, negativeSize, truncatedHeader, truncatedBlock, sizeOverflow
}

/// File shape for rclone crypt v1.75.1 and the OpenCloud Web v8 compatible profile.
/// This does not authenticate a header, nonce, length or content. It grants no file access.
/// In particular, removing complete trailing blocks can leave a valid shape.
/// Reference: rclone v1.75.1 backend/crypt/cipher.go, EncryptedSize and DecryptedSize.
public enum RcloneCryptFileFraming {
  public static let headerSize = 32
  public static let nonceSize = 24
  public static let payloadBlockSize = 65_536
  public static let tagSize = 16
  public static let ciphertextBlockSize = payloadBlockSize + tagSize

  /// Largest payload whose framed length fits in a signed file offset.
  public static let maximumFilePlaintextSize: Int64 = {
    let body = Int64.max - Int64(headerSize)
    let block = Int64(ciphertextBlockSize)
    return body / block * Int64(payloadBlockSize) + max(0, body % block - Int64(tagSize))
  }()
  private static let magic: [UInt8] = [0x52, 0x43, 0x4c, 0x4f, 0x4e, 0x45, 0, 0]

  /// An admitted header shape, not a verified key or password proof.
  public struct Header: Equatable, Sendable {
    public let nonce: Data

    fileprivate init(nonce: Data) { self.nonce = nonce }
  }

  /// Supply exactly the 32-byte header, not the complete file or an arbitrary prefix.
  /// All 24-byte nonce values are structurally possible; no randomness is proved here.
  public static func parseHeader(_ bytes: Data) throws -> Header {
    guard bytes.count == headerSize else { throw RcloneCryptFramingError.invalidHeaderLength }
    guard isHeaderPrefix(bytes) else {
      throw RcloneCryptFramingError.badMagic
    }
    return Header(nonce: Data(bytes.dropFirst(magic.count)))
  }

  static func isHeaderPrefix(_ bytes: Data) -> Bool {
    bytes.count <= headerSize && bytes.prefix(magic.count).elementsEqual(magic.prefix(bytes.count))
  }

  /// Canonical encoded length. An empty file has only its 32-byte header, with no tag.
  public static func ciphertextSize(forPlaintextSize size: Int64) throws -> Int64 {
    guard size >= 0 else { throw RcloneCryptFramingError.negativeSize }
    let blocks = size / Int64(payloadBlockSize)
    let remainder = size % Int64(payloadBlockSize)
    let body = try multiply(blocks, Int64(ciphertextBlockSize))
    let complete = try add(Int64(headerSize), body)
    guard remainder != 0 else { return complete }
    return try add(complete, Int64(tagSize) + remainder)
  }

  /// Unauthenticated payload length implied by the encoded length, without reading content.
  /// A nonempty final block requires a 16-byte tag and at least one payload byte.
  public static func plaintextSize(forCiphertextSize size: Int64) throws -> Int64 {
    guard size >= 0 else { throw RcloneCryptFramingError.negativeSize }
    guard size >= Int64(headerSize) else { throw RcloneCryptFramingError.truncatedHeader }
    let body = size - Int64(headerSize)
    let blocks = body / Int64(ciphertextBlockSize)
    let remainder = body % Int64(ciphertextBlockSize)
    guard remainder == 0 || remainder > Int64(tagSize) else {
      throw RcloneCryptFramingError.truncatedBlock
    }
    let complete = try multiply(blocks, Int64(payloadBlockSize))
    guard remainder != 0 else { return complete }
    return try add(complete, remainder - Int64(tagSize))
  }

  private static func add(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
    let result = lhs.addingReportingOverflow(rhs)
    guard !result.overflow else { throw RcloneCryptFramingError.sizeOverflow }
    return result.partialValue
  }

  private static func multiply(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
    let result = lhs.multipliedReportingOverflow(by: rhs)
    guard !result.overflow else { throw RcloneCryptFramingError.sizeOverflow }
    return result.partialValue
  }
}
