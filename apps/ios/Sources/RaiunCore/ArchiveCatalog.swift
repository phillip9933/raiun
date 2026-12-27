import Foundation

public struct ArchiveMember: Equatable, Sendable {
  public let path: String
  public let isFolder: Bool
  public let size: Int64

  fileprivate func matches(_ selection: Self) -> Bool {
    !isFolder && !selection.isFolder && size == selection.size
      && path.utf8.elementsEqual(selection.path.utf8)
  }
}

public enum ArchiveCatalogError: Error, Equatable {
  case invalidArchive
  case unsupportedArchive
  case limitExceeded
  case unsafePath
}

/// Reads bounded archive metadata and, on explicit selection, one regular member.
public enum ArchiveCatalog {
  public static let maximumBytes = 8 * 1_024 * 1_024
  private static let maximumMembers = 1_024
  private static let maximumPathBytes = 1_024
  private static let maximumComponentBytes = 255
  private static let maximumComponents = 32
  private static let tarBlockBytes = 512

  public static func read(
    _ bytes: Data, extension fileExtension: String, fileName: String? = nil
  ) throws -> [ArchiveMember] {
    try parse(bytes, extension: fileExtension, fileName: fileName, selecting: nil).members
  }

  static func validateSelection(_ selection: ArchiveMember) throws {
    guard !selection.isFolder, selection.size >= 0 else {
      throw ArchiveCatalogError.unsupportedArchive
    }
    guard selection.size <= maximumBytes else { throw ArchiveCatalogError.limitExceeded }
  }

  static func extract(
    _ selection: ArchiveMember, from bytes: Data, extension fileExtension: String,
    fileName: String? = nil
  ) throws -> Data {
    try validateSelection(selection)
    let contents = try parse(
      bytes, extension: fileExtension, fileName: fileName, selecting: selection)
    guard let selected = contents.selectedBytes else { throw ArchiveCatalogError.invalidArchive }
    return selected
  }

  private struct Contents {
    let members: [ArchiveMember]
    let selectedBytes: Data?
  }

  private static func parse(
    _ bytes: Data, extension fileExtension: String, fileName: String?, selecting: ArchiveMember?
  ) throws -> Contents {
    guard bytes.count <= maximumBytes else { throw ArchiveCatalogError.limitExceeded }
    let reader = ArchiveBytes(bytes: Array(bytes))
    let suffix = fileExtension.hasPrefix(".") ? String(fileExtension.dropFirst()) : fileExtension
    let contents: Contents
    switch suffix.lowercased() {
    case "zip": return try ZipCatalog(reader: reader, selection: selecting).read()
    case "tar": contents = try readTar(reader, selecting: selecting)
    case "tar.gz", "tgz":
      contents = try readGzip(reader, fileName: fileName, tar: true, selecting: selecting)
    case "gz":
      contents = try readGzip(
        reader, fileName: fileName, tar: fileName?.lowercased().hasSuffix(".tar.gz") == true,
        selecting: selecting)
    default: throw ArchiveCatalogError.unsupportedArchive
    }
    try validatePaths(contents.members)
    return contents
  }

  private static func validatePaths(_ members: [ArchiveMember]) throws {
    var paths: [String: ArchiveMember] = [:]
    for member in members {
      let key = member.path.lowercased().precomposedStringWithCanonicalMapping
      guard paths.updateValue(member, forKey: key) == nil else {
        throw ArchiveCatalogError.unsafePath
      }
    }
    for path in paths.keys {
      var end = path.endIndex
      while let slash = path.unicodeScalars[..<end].lastIndex(of: "/") {
        guard paths[String(path.unicodeScalars[..<slash])]?.isFolder != false else {
          throw ArchiveCatalogError.unsafePath
        }
        end = slash
      }
    }
  }

  private static func member(
    _ name: String, isFolder: Bool, size: Int
  ) throws -> ArchiveMember {
    let path = isFolder && name.hasSuffix("/") ? String(name.dropLast()) : name
    let components = path.components(separatedBy: "/")
    guard path.utf8.count <= maximumPathBytes,
      components.count <= maximumComponents,
      components.allSatisfy({
        !$0.isEmpty && $0.utf8.first != 46 && $0.last?.isWhitespace == false && $0.utf8.last != 46
          && $0.utf8.count <= maximumComponentBytes
      }),
      path.unicodeScalars.allSatisfy({
        !"\\:<>\"|?*".unicodeScalars.contains($0)
          && $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
      })
    else { throw ArchiveCatalogError.unsafePath }
    return ArchiveMember(path: path, isFolder: isFolder, size: Int64(size))
  }

  private static func readTar(_ reader: ArchiveBytes, selecting: ArchiveMember?) throws -> Contents
  {
    guard reader.size.isMultiple(of: tarBlockBytes) else {
      throw ArchiveCatalogError.invalidArchive
    }
    var catalog = TarCatalog(selection: selecting)
    for offset in stride(from: 0, to: reader.size, by: tarBlockBytes) {
      try catalog.addBlock(reader, offset)
    }
    return try catalog.finish()
  }

  private static func readGzip(
    _ reader: ArchiveBytes, fileName: String?, tar: Bool, selecting: ArchiveMember?
  ) throws -> Contents {
    let archive = ArchiveGzip(reader: reader)
    let headerMember = try archive.name().map(gzipMember)
    if tar {
      var catalog = TarCatalog(selection: selecting)
      try archive.read(blockBytes: tarBlockBytes) {
        guard $0.count == tarBlockBytes else { throw ArchiveCatalogError.invalidArchive }
        try catalog.addBlock(ArchiveBytes(bytes: Array($0)), 0)
      }
      return try catalog.finish()
    }
    let member: ArchiveMember
    if let headerMember {
      member = headerMember
    } else {
      guard let fileName, fileName.lowercased().hasSuffix(".gz") else {
        throw ArchiveCatalogError.unsafePath
      }
      member = try gzipMember(String(fileName.dropLast(3)))
    }
    let selection = selecting.flatMap { $0.path.utf8.elementsEqual(member.path.utf8) ? $0 : nil }
    var payload = Data()
    let size = try archive.read(maximumBytes: selection.map { Int($0.size) } ?? maximumBytes) {
      if selection != nil { payload.append(contentsOf: $0) }
    }
    let actual = ArchiveMember(path: member.path, isFolder: false, size: Int64(size))
    return Contents(
      members: [actual], selectedBytes: selection?.matches(actual) == true ? payload : nil)
  }

  private static func gzipMember(_ name: String) throws -> ArchiveMember {
    guard !name.utf8.contains(47) else { throw ArchiveCatalogError.unsafePath }
    return try member(name, isFolder: false, size: 0)
  }

  private struct TarCatalog {
    let selection: ArchiveMember?
    private var members: [ArchiveMember] = []
    private var dataBlocks = 0
    private var endBlocks = 0
    private var selectedBytes: Data?
    private var selectedBytesRemaining = 0

    init(selection: ArchiveMember?) { self.selection = selection }

    mutating func addBlock(_ reader: ArchiveBytes, _ offset: Int) throws {
      try Task.checkCancellation()
      if dataBlocks > 0 {
        dataBlocks -= 1
        if selectedBytesRemaining > 0 {
          let count = min(tarBlockBytes, selectedBytesRemaining)
          selectedBytes?.append(contentsOf: reader.bytes[offset..<offset + count])
          selectedBytesRemaining -= count
        }
        return
      }
      if reader.zeros(offset, tarBlockBytes) {
        endBlocks += 1
        return
      }
      guard endBlocks == 0 else { throw ArchiveCatalogError.invalidArchive }
      guard members.count < maximumMembers else { throw ArchiveCatalogError.limitExceeded }
      let entry = try readTarHeader(reader, offset)
      guard entry.size <= maximumBytes else { throw ArchiveCatalogError.limitExceeded }
      members.append(entry)
      dataBlocks = (Int(entry.size) + tarBlockBytes - 1) / tarBlockBytes
      if selection?.matches(entry) == true {
        selectedBytes = Data()
        selectedBytesRemaining = Int(entry.size)
      }
    }

    func finish() throws -> Contents {
      guard endBlocks >= 2 else { throw ArchiveCatalogError.invalidArchive }
      return Contents(members: members, selectedBytes: selectedBytes)
    }
  }

  private static func readTarHeader(_ reader: ArchiveBytes, _ offset: Int) throws -> ArchiveMember {
    guard try reader.text(offset + 257, 6) == "ustar\0", try reader.text(offset + 263, 2) == "00"
    else {
      throw ArchiveCatalogError.unsupportedArchive
    }
    let checksum = (0..<tarBlockBytes).reduce(0) {
      $0 + ((148...155).contains($1) ? 32 : reader.byte(offset + $1))
    }
    guard try reader.octal(offset + 148, 8) == checksum else {
      throw ArchiveCatalogError.invalidArchive
    }
    let type = reader.byte(offset + 156)
    let isFolder = type == 53  // ASCII 5
    guard isFolder || type == 0 || type == 48, reader.zeros(offset + 157, 100) else {
      throw ArchiveCatalogError.unsupportedArchive
    }
    let size = try reader.octal(offset + 124, 12)
    guard !isFolder || size == 0 else { throw ArchiveCatalogError.invalidArchive }
    let name = try reader.tarName(offset, 100)
    let prefix = try reader.tarName(offset + 345, 155)
    return try member(prefix.isEmpty ? name : "\(prefix)/\(name)", isFolder: isFolder, size: size)
  }

  private struct ZipCatalog {
    let reader: ArchiveBytes
    let selection: ArchiveMember?

    func read() throws -> Contents {
      let end = try directoryEnd()
      let count = reader.u16(end + 10)
      guard reader.u16(end + 4) == 0, reader.u16(end + 6) == 0 else {
        throw ArchiveCatalogError.unsupportedArchive
      }
      guard count == reader.u16(end + 8), count <= maximumMembers else {
        throw ArchiveCatalogError.invalidArchive
      }
      let start = try reader.offset(end + 16)
      guard start <= end, reader.u32(end + 12) == end - start else {
        throw ArchiveCatalogError.invalidArchive
      }

      var rows: [ZipEntry] = []
      var cursor = start
      for _ in 0..<count {
        let row = try readEntry(cursor, end)
        rows.append(row)
        cursor = row.next
      }
      guard cursor == end else { throw ArchiveCatalogError.invalidArchive }
      // Require a unique, unambiguous local record for every central directory entry.
      var dataEnd = 0
      var selected: (row: ZipEntry, offset: Int)?
      for row in rows.sorted(by: { $0.offset < $1.offset }) {
        guard row.offset == dataEnd else { throw ArchiveCatalogError.invalidArchive }
        let dataOffset = try localDataOffset(row, limit: start)
        dataEnd = dataOffset + row.compressed
        if row.flags & 8 != 0 { dataEnd = try descriptorEnd(row, dataEnd, start) }
        if selection?.matches(row.member) == true {
          guard selected == nil else { throw ArchiveCatalogError.unsafePath }
          selected = (row, dataOffset)
        }
      }
      guard dataEnd == start else { throw ArchiveCatalogError.invalidArchive }
      let members = rows.map(\.member)
      try validatePaths(members)
      guard let (row, offset) = selected else {
        return Contents(members: members, selectedBytes: nil)
      }
      let compressed = reader.bytes[offset..<offset + row.compressed]
      let payload = try ArchiveInflate.zipMember(
        compressed, deflated: row.method == 8, length: Int(row.member.size),
        checksum: UInt32(row.crc))
      return Contents(members: members, selectedBytes: payload)
    }

    private func directoryEnd() throws -> Int {
      let last = reader.size - 22
      guard last >= 0 else { throw ArchiveCatalogError.invalidArchive }
      for offset in stride(from: last, through: max(0, last - 65_535), by: -1)
      where reader.u32(offset) == 0x0605_4b50 && reader.u16(offset + 20) == last - offset {
        return offset
      }
      throw ArchiveCatalogError.invalidArchive
    }

    private func readEntry(_ cursor: Int, _ end: Int) throws -> ZipEntry {
      try reader.region(cursor, 46, limit: end)
      guard reader.u32(cursor) == 0x0201_4b50 else { throw ArchiveCatalogError.invalidArchive }
      let flags = reader.u16(cursor + 8)
      let method = reader.u16(cursor + 10)
      guard flags & 0x080e == flags, method == 0 || method == 8, method == 8 || flags & 6 == 0
      else {
        throw ArchiveCatalogError.unsupportedArchive
      }
      let nameSize = reader.u16(cursor + 28)
      let extraSize = reader.u16(cursor + 30)
      let commentSize = reader.u16(cursor + 32)
      let nameOffset = cursor + 46
      try reader.region(nameOffset, nameSize + extraSize + commentSize, limit: end)
      guard (1...maximumPathBytes + 1).contains(nameSize) else {
        throw ArchiveCatalogError.unsafePath
      }
      try checkExtras(nameOffset + nameSize, extraSize)
      guard reader.u16(cursor + 34) == 0 else { throw ArchiveCatalogError.unsupportedArchive }
      let attrs = reader.u32(cursor + 38)
      let type = attrs >> 28
      guard
        flags & 0x800 != 0
          || (nameOffset..<nameOffset + nameSize).allSatisfy({ reader.byte($0) < 128 })
      else { throw ArchiveCatalogError.unsupportedArchive }
      let name = try reader.text(nameOffset, nameSize)
      let isFolder = name.hasSuffix("/")
      guard attrs & 2 == 0, attrs & 16 == 0 || isFolder, type == 0 || type == (isFolder ? 4 : 8)
      else { throw ArchiveCatalogError.unsupportedArchive }
      let size = reader.u32(cursor + 24)
      let compressed = try reader.offset(cursor + 20)
      guard size != 0xffff_ffff, !isFolder || size == 0, method != 0 || size == compressed else {
        throw ArchiveCatalogError.invalidArchive
      }
      return ZipEntry(
        member: try member(name, isFolder: isFolder, size: size),
        offset: try reader.offset(cursor + 42), nameOffset: nameOffset, nameSize: nameSize,
        next: nameOffset + nameSize + extraSize + commentSize, flags: flags, method: method,
        crc: reader.u32(cursor + 16), compressed: compressed,
        versionNeeded: reader.u16(cursor + 6), timestamp: reader.u32(cursor + 12))
    }

    private func localDataOffset(_ row: ZipEntry, limit: Int) throws -> Int {
      let offset = row.offset
      try reader.region(offset, 30, limit: limit)
      guard reader.u32(offset) == 0x0403_4b50,
        reader.u16(offset + 6) == row.flags, reader.u16(offset + 8) == row.method
      else { throw ArchiveCatalogError.invalidArchive }
      if selection != nil {
        guard reader.u16(offset + 4) == row.versionNeeded, reader.u32(offset + 10) == row.timestamp
        else { throw ArchiveCatalogError.invalidArchive }
      }
      let streaming = row.flags & 8 != 0
      try checkLocalValue(reader.u32(offset + 14), row.crc, streaming)
      try checkLocalValue(reader.u32(offset + 18), row.compressed, streaming)
      try checkLocalValue(reader.u32(offset + 22), Int(row.member.size), streaming)
      let nameSize = reader.u16(offset + 26)
      let extraSize = reader.u16(offset + 28)
      let nameOffset = offset + 30
      guard nameSize == row.nameSize else { throw ArchiveCatalogError.invalidArchive }
      try reader.region(nameOffset, nameSize + extraSize + row.compressed, limit: limit)
      guard
        (0..<nameSize).allSatisfy({
          reader.byte(nameOffset + $0) == reader.byte(row.nameOffset + $0)
        })
      else { throw ArchiveCatalogError.invalidArchive }
      try checkExtras(nameOffset + nameSize, extraSize)
      return nameOffset + nameSize + extraSize
    }

    private func checkLocalValue(_ actual: Int, _ expected: Int, _ streaming: Bool) throws {
      guard actual == expected || (streaming && actual == 0) else {
        throw ArchiveCatalogError.invalidArchive
      }
    }

    private func descriptorEnd(_ row: ZipEntry, _ dataEnd: Int, _ limit: Int) throws -> Int {
      try reader.region(dataEnd, 12, limit: limit)
      let descriptor = reader.u32(dataEnd) == 0x0807_4b50 ? dataEnd + 4 : dataEnd
      try reader.region(descriptor, 12, limit: limit)
      guard reader.u32(descriptor) == row.crc,
        reader.u32(descriptor + 4) == row.compressed, reader.u32(descriptor + 8) == row.member.size
      else { throw ArchiveCatalogError.invalidArchive }
      return descriptor + 12
    }

    private func checkExtras(_ offset: Int, _ size: Int) throws {
      let end = offset + size
      var cursor = offset
      while cursor < end {
        try reader.region(cursor, 4, limit: end)
        let type = reader.u16(cursor)
        // Only timestamp and UID/GID extras have an understood, inert meaning during extraction.
        let supported =
          selection != nil
          ? (type == 0x5455 || type == 0x7875)
          : (type != 1 && type != 0x7075 && type != 0x9901)
        guard supported
        else {
          throw ArchiveCatalogError.unsupportedArchive
        }
        let fieldSize = reader.u16(cursor + 2)
        try reader.region(cursor + 4, fieldSize, limit: end)
        cursor += 4 + fieldSize
      }
    }
  }

  private struct ZipEntry {
    let member: ArchiveMember
    let offset: Int
    let nameOffset: Int
    let nameSize: Int
    let next: Int
    let flags: Int
    let method: Int
    let crc: Int
    let compressed: Int
    let versionNeeded: Int
    let timestamp: Int
  }

  struct ArchiveBytes {
    let bytes: [UInt8]
    var size: Int { bytes.count }

    func region(_ offset: Int, _ length: Int, limit: Int? = nil) throws {
      let end = limit ?? size
      guard offset >= 0, length >= 0, offset <= end, length <= end - offset else {
        throw ArchiveCatalogError.invalidArchive
      }
    }

    func byte(_ offset: Int) -> Int { Int(bytes[offset]) }
    func u16(_ offset: Int) -> Int { byte(offset) | (byte(offset + 1) << 8) }
    func u32(_ offset: Int) -> Int { u16(offset) | (u16(offset + 2) << 16) }

    func offset(_ position: Int) throws -> Int {
      let value = u32(position)
      guard value <= size else { throw ArchiveCatalogError.invalidArchive }
      return value
    }

    func zeros(_ offset: Int, _ length: Int) -> Bool {
      bytes[offset..<offset + length].allSatisfy { $0 == 0 }
    }

    func text(_ offset: Int, _ length: Int) throws -> String {
      guard let text = String(bytes: bytes[offset..<offset + length], encoding: .utf8) else {
        throw ArchiveCatalogError.invalidArchive
      }
      return text
    }

    func tarName(_ offset: Int, _ length: Int) throws -> String {
      let end = offset + length
      let firstZero = bytes[offset..<end].firstIndex(of: 0) ?? end
      guard zeros(firstZero, end - firstZero) else { throw ArchiveCatalogError.invalidArchive }
      return try text(offset, firstZero - offset)
    }

    func octal(_ offset: Int, _ length: Int) throws -> Int {
      let field = try text(offset, length)
      let padding = CharacterSet(charactersIn: " \0")
      let value = field.trimmingCharacters(in: padding)
      guard !value.isEmpty, !field.drop(while: { $0 == " " }).hasPrefix("\0"),
        value.utf8.allSatisfy({ (48...55).contains($0) }), let result = Int(value, radix: 8)
      else { throw ArchiveCatalogError.invalidArchive }
      return result
    }
  }
}
