/// One gzip member. The compressed input stays bounded by the preview's admission limit.
struct ArchiveGzip {
  let reader: ArchiveCatalog.ArchiveBytes
  private static let headerBytes = 10
  private static let trailerBytes = 8
  private static let fileNameBytes = 255
  private static let flagExtra = 4
  private static let flagName = 8

  func name() throws -> String? {
    let end = reader.size - Self.trailerBytes
    try reader.region(0, Self.headerBytes, limit: end)
    guard reader.u16(0) == 0x8b1f, reader.byte(2) == 8, reader.byte(3) & 0xe0 == 0 else {
      throw ArchiveCatalogError.invalidArchive
    }
    let flags = reader.byte(3)
    guard flags & Self.flagName != 0 else { return nil }
    var start = Self.headerBytes
    if flags & Self.flagExtra != 0 {
      try reader.region(start, 2, limit: end)
      start += 2 + reader.u16(start)
      try reader.region(start, 0, limit: end)
    }
    let stop = min(end, start + Self.fileNameBytes + 1)
    guard let zero = reader.bytes[start..<stop].firstIndex(of: 0) else {
      throw ArchiveCatalogError.invalidArchive
    }
    return try reader.text(start, zero - start)
  }

  @discardableResult
  func read(
    blockBytes: Int = ArchiveInflate.bufferBytes, maximumBytes: Int = ArchiveCatalog.maximumBytes,
    onBlock: (ArraySlice<UInt8>) throws -> Void
  ) throws -> Int {
    // Gzip mode verifies the optional header checksum and the CRC32 and ISIZE trailer.
    try ArchiveInflate.read(
      reader.bytes[...], format: .gzip, blockBytes: blockBytes, maximumBytes: maximumBytes,
      onBlock: onBlock)
  }
}
