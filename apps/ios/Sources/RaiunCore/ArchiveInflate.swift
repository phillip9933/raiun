import Foundation
import zlib

enum ArchiveInflate {
  enum Format: Int32 {
    case rawDeflate = -15
    case gzip = 31
  }

  static let bufferBytes = 16 * 1_024

  static func zipMember(
    _ compressed: ArraySlice<UInt8>, deflated: Bool, length: Int, checksum: UInt32
  ) throws -> Data {
    let bytes: Data
    if deflated {
      var payload = Data()
      try read(compressed, format: .rawDeflate, blockBytes: bufferBytes, maximumBytes: length) {
        payload.append(contentsOf: $0)
      }
      bytes = payload
    } else {
      bytes = Data(compressed)
    }
    guard bytes.count == length else { throw ArchiveCatalogError.invalidArchive }
    let actual = bytes.withUnsafeBytes {
      UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)))
    }
    guard actual == checksum else { throw ArchiveCatalogError.invalidArchive }
    return bytes
  }

  @discardableResult
  static func read(
    _ compressed: ArraySlice<UInt8>, format: Format, blockBytes: Int, maximumBytes: Int,
    onBlock: (ArraySlice<UInt8>) throws -> Void
  ) throws -> Int {
    var stream = z_stream()
    guard
      inflateInit2_(&stream, format.rawValue, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        == Z_OK
    else { throw ArchiveCatalogError.invalidArchive }
    defer { inflateEnd(&stream) }
    return try compressed.withUnsafeBufferPointer { input in
      stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
      stream.avail_in = uInt(input.count)
      defer { stream.next_in = nil }
      return try readBlocks(
        stream: &stream, blockBytes: blockBytes, maximumBytes: maximumBytes, onBlock: onBlock)
    }
  }

  private static func readBlocks(
    stream: inout z_stream, blockBytes: Int, maximumBytes: Int,
    onBlock: (ArraySlice<UInt8>) throws -> Void
  ) throws -> Int {
    var buffer = [UInt8](repeating: 0, count: blockBytes)
    var offset = 0
    var written = 0
    while true {
      try Task.checkCancellation()
      let available = blockBytes - offset
      let previousInput = stream.avail_in
      let status = buffer.withUnsafeMutableBufferPointer { output in
        stream.next_out = output.baseAddress?.advanced(by: offset)
        stream.avail_out = uInt(available)
        defer { stream.next_out = nil }
        return zlib.inflate(&stream, Z_NO_FLUSH)
      }
      let count = available - Int(stream.avail_out)
      guard
        status == Z_STREAM_END || (status == Z_OK && (count > 0 || stream.avail_in < previousInput))
      else { throw ArchiveCatalogError.invalidArchive }
      guard count <= maximumBytes - written else { throw ArchiveCatalogError.limitExceeded }
      written += count
      offset += count
      if offset == blockBytes || (status == Z_STREAM_END && offset > 0) {
        try onBlock(buffer[..<offset])
        offset = 0
      }
      if status == Z_STREAM_END {
        // Reject trailing bytes or another gzip stream after the first member.
        guard stream.avail_in == 0 else { throw ArchiveCatalogError.invalidArchive }
        return written
      }
    }
  }
}
