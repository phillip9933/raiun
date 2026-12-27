import Foundation
import XCTest
import zlib

@testable import RaiunCore

final class ArchiveCatalogTests: XCTestCase {
  func testReadsStoredDeflatedAndStreamingZIPEntries() throws {
    let expected = [
      ArchiveMember(path: "reports", isFolder: true, size: 0),
      ArchiveMember(path: "reports/café.txt", isFolder: false, size: 6),
      ArchiveMember(path: "brief.txt", isFolder: false, size: 5),
    ]
    XCTAssertEqual(try ArchiveCatalog.read(normalZip, extension: ".ZIP"), expected)
    XCTAssertEqual(try ArchiveCatalog.read(streamingZip, extension: "zip"), expected)
  }

  func testRefusesInconsistentZIPRecordsAndUnsafeMembers() throws {
    let center = try XCTUnwrap(normalZip.range(of: Data([0x50, 0x4b, 1, 2]))?.lowerBound)
    let descriptor = try XCTUnwrap(streamingZip.range(of: Data([0x50, 0x4b, 7, 8]))?.lowerBound)
    let cases = [
      duplicateZip,
      Data(normalZip.dropLast()),
      changed(normalZip, 30, 109),
      changed(normalZip, center + 46, 46),
      changed(normalZip, center + 8, 1),
      changed(normalZip, center + 41, 0xa1),
      changed(normalZip, center + 42, 1),
      changed(streamingZip, descriptor + 4, 1),
    ]
    for bytes in cases {
      XCTAssertThrowsError(try ArchiveCatalog.read(bytes, extension: "zip"))
    }
  }

  func testReadsPosixTARAndRefusesInvalidOrLinkedMembers() throws {
    let tar = padded(tarFolder) + padded(tarFile) + padded(Data("sample".utf8))
    let end = Data(count: 1_024)
    XCTAssertEqual(
      try ArchiveCatalog.read(tar + end, extension: "tar"),
      [
        ArchiveMember(path: "reports", isFolder: true, size: 0),
        ArchiveMember(path: "reports/café.txt", isFolder: false, size: 6),
      ])
    for bytes in [tar, changed(tar, 0, 109) + end, tar + padded(tarLink) + end] {
      XCTAssertThrowsError(try ArchiveCatalog.read(bytes, extension: "tar"))
    }
  }

  func testRefusesUnsupportedAndOversizedArchives() {
    XCTAssertThrowsError(try ArchiveCatalog.read(normalZip, extension: "tgz"))
    XCTAssertThrowsError(
      try ArchiveCatalog.read(Data(count: ArchiveCatalog.maximumBytes + 1), extension: "zip"))
  }

  func testReadsGzipNameOrSafeSourceNameAndVerifiesEmptyPayload() throws {
    let content = Data("sample".utf8)
    let named = try gzip(content, name: Data("café.txt".utf8), includeOptions: true)
    XCTAssertEqual(
      try ArchiveCatalog.read(named, extension: ".GZ", fileName: "archive.gz"),
      [ArchiveMember(path: "café.txt", isFolder: false, size: 6)])
    XCTAssertEqual(
      try ArchiveCatalog.read(gzip(Data()), extension: "gz", fileName: "report.txt.GZ"),
      [ArchiveMember(path: "report.txt", isFolder: false, size: 0)])
  }

  func testReadsGzipTarWithExistingTarRules() throws {
    let tar = padded(tarFolder) + padded(tarFile) + padded(Data("sample".utf8))
    let archive = try gzip(tar + Data(count: 1_024), name: Data("reports.tar".utf8))
    let expected = [
      ArchiveMember(path: "reports", isFolder: true, size: 0),
      ArchiveMember(path: "reports/café.txt", isFolder: false, size: 6),
    ]
    XCTAssertEqual(try ArchiveCatalog.read(archive, extension: ".TGZ"), expected)
    XCTAssertEqual(try ArchiveCatalog.read(archive, extension: "tar.gz"), expected)
    XCTAssertEqual(
      try ArchiveCatalog.read(archive, extension: "gz", fileName: "archive.TAR.GZ"), expected)

    for invalidTar in [tar, tar + Data(count: 1_030), tar + padded(tarLink) + Data(count: 1_024)] {
      XCTAssertThrowsError(try ArchiveCatalog.read(gzip(invalidTar), extension: "tgz"))
    }
  }

  func testRejectsGzipCorruptionConcatenationAndTrailingBytes() throws {
    let archive = try gzip(Data("sample".utf8), name: Data("demo.txt".utf8), includeOptions: true)
    let cases = [
      changed(archive, 3, 0xe0),
      changed(archive, 4, 1),  // covered by the header checksum
      changed(archive, archive.count - 8, 0),  // CRC32
      changed(archive, archive.count - 4, 7),  // ISIZE
      Data(archive.dropLast()),
      archive + Data([0]),
      archive + (try gzip(Data())),
    ]
    for bytes in cases {
      XCTAssertThrowsError(try ArchiveCatalog.read(bytes, extension: "gz"))
    }
  }

  func testRejectsUnsafeOrUndecodableGzipNames() throws {
    let invalidNames = [
      "../report.txt", "b/a.txt", "\\system", "", "bad\u{E0001}.txt",
      String(repeating: "a", count: 256),
    ]
    for name in invalidNames.map({ Data($0.utf8) }) + [Data([0xc3, 0x28])] {
      XCTAssertThrowsError(
        try ArchiveCatalog.read(gzip(Data(), name: name), extension: "gz", fileName: "safe.gz"))
    }
    for source in [nil, ".gz", "../report.gz"] {
      XCTAssertThrowsError(try ArchiveCatalog.read(gzip(Data()), extension: "gz", fileName: source))
    }
  }

  func testLimitsInflatedGzipSizeInsteadOfTrustingTheTrailer() throws {
    let limit = ArchiveCatalog.maximumBytes
    let valid = try gzip(Data(count: limit))
    XCTAssertEqual(
      try ArchiveCatalog.read(valid, extension: "gz", fileName: "limit.gz").first?.size,
      Int64(limit))
    let oversized = try gzip(Data(count: limit + 1))
    XCTAssertThrowsError(try ArchiveCatalog.read(oversized, extension: "gz", fileName: "limit.gz"))
    let understated = Data(oversized.dropLast(4)) + valid.suffix(4)
    XCTAssertThrowsError(
      try ArchiveCatalog.read(understated, extension: "gz", fileName: "limit.gz"))
  }

  func testExtractsOnlyAnExactRegularZIPMember() throws {
    let stored = ArchiveMember(path: "reports/café.txt", isFolder: false, size: 6)
    let deflated = ArchiveMember(path: "brief.txt", isFolder: false, size: 5)
    for bytes in [normalZip, streamingZip] {
      XCTAssertEqual(
        try ArchiveCatalog.extract(stored, from: bytes, extension: "zip"), Data("sample".utf8))
      XCTAssertEqual(
        try ArchiveCatalog.extract(deflated, from: bytes, extension: "zip"), Data("brief".utf8))
      for invalid in [
        ArchiveMember(path: "reports", isFolder: true, size: 0),
        ArchiveMember(path: "reports", isFolder: false, size: 0),
        ArchiveMember(path: "reports/cafe\u{301}.txt", isFolder: false, size: 6),
        ArchiveMember(path: "Brief.txt", isFolder: false, size: 5),
        ArchiveMember(path: "brief.txt", isFolder: false, size: 6),
      ] {
        XCTAssertThrowsError(try ArchiveCatalog.extract(invalid, from: bytes, extension: "zip"))
      }
    }
    let payload = try XCTUnwrap(normalZip.range(of: Data("sample".utf8))?.lowerBound)
    XCTAssertThrowsError(
      try ArchiveCatalog.extract(stored, from: changed(normalZip, payload, 0), extension: "zip"))
    XCTAssertThrowsError(
      try ArchiveCatalog.extract(deflated, from: duplicateZip, extension: "zip"))
  }

  func testRejectsZipCRCAndSizeMismatchEvenWithConsistentHeaders() throws {
    let payload = Data("sample".utf8)
    let rawDeflate = Data(try gzip(payload).dropFirst(10).dropLast(8))
    let member = ArchiveMember(path: "file", isFolder: false, size: Int64(payload.count))
    for bytes in [
      singleZip(compressed: rawDeflate, declaredSize: payload.count, crc: 0),
      singleZip(
        compressed: rawDeflate + Data([0]), declaredSize: payload.count, crc: checksum(payload)),
      singleZip(
        compressed: Data(rawDeflate.dropLast()), declaredSize: payload.count, crc: checksum(payload)
      ),
      singleZip(
        compressed: rawDeflate, declaredSize: payload.count, crc: checksum(payload),
        extraType: 0x756e),
      changed(
        singleZip(compressed: rawDeflate, declaredSize: payload.count, crc: checksum(payload)),
        4, 0),
    ] {
      XCTAssertEqual(try ArchiveCatalog.read(bytes, extension: "zip"), [member])
      XCTAssertThrowsError(try ArchiveCatalog.extract(member, from: bytes, extension: "zip"))
    }
  }

  func testBoundsDeflatedMemberOutputAndAllowsEmptyMember() throws {
    for length in [0, ArchiveCatalog.maximumBytes] {
      let payload = Data(count: length)
      let compressed = Data(try gzip(payload).dropFirst(10).dropLast(8))
      let archive = singleZip(compressed: compressed, declaredSize: length, crc: checksum(payload))
      let member = try XCTUnwrap(ArchiveCatalog.read(archive, extension: "zip").first)
      XCTAssertEqual(try ArchiveCatalog.extract(member, from: archive, extension: "zip"), payload)
    }
    let payload = Data(count: ArchiveCatalog.maximumBytes + 1)
    let compressed = Data(try gzip(payload).dropFirst(10).dropLast(8))
    let archive = singleZip(
      compressed: compressed, declaredSize: ArchiveCatalog.maximumBytes, crc: checksum(payload))
    let member = try XCTUnwrap(ArchiveCatalog.read(archive, extension: "zip").first)
    XCTAssertThrowsError(try ArchiveCatalog.extract(member, from: archive, extension: "zip")) {
      XCTAssertEqual($0 as? ArchiveCatalogError, .limitExceeded)
    }
  }

  func testExtractsTarAndSingleGzipOnlyAfterContainerValidation() throws {
    let payload = Data("sample".utf8)
    let member = ArchiveMember(path: "reports/café.txt", isFolder: false, size: 6)
    let tar = padded(tarFolder) + padded(tarFile) + padded(payload)
    let end = Data(count: 1_024)
    XCTAssertEqual(try ArchiveCatalog.extract(member, from: tar + end, extension: "tar"), payload)
    XCTAssertEqual(
      try ArchiveCatalog.extract(member, from: gzip(tar + end), extension: "tgz"), payload)
    XCTAssertEqual(
      try ArchiveCatalog.extract(
        member, from: gzip(tar + end), extension: "gz", fileName: "source.TAR.GZ"), payload)
    XCTAssertThrowsError(try ArchiveCatalog.extract(member, from: tar, extension: "tar"))
    XCTAssertThrowsError(
      try ArchiveCatalog.extract(member, from: tar + padded(tarLink) + end, extension: "tar"))

    let gzipMember = ArchiveMember(path: "report.txt", isFolder: false, size: 6)
    let gzipBytes = try gzip(payload, name: Data(gzipMember.path.utf8))
    XCTAssertEqual(
      try ArchiveCatalog.extract(gzipMember, from: gzipBytes, extension: "gz"), payload)
    XCTAssertEqual(
      try ArchiveCatalog.extract(
        gzipMember, from: gzip(payload), extension: "gz", fileName: "report.txt.gz"), payload)
    XCTAssertThrowsError(
      try ArchiveCatalog.extract(gzipMember, from: gzipBytes + Data([0]), extension: "gz"))
    XCTAssertThrowsError(
      try ArchiveCatalog.extract(
        gzipMember, from: changed(gzipBytes, gzipBytes.count - 8, 0), extension: "gz"))
  }

  private func singleZip(
    compressed: Data, declaredSize: Int, crc: UInt32, extraType: UInt16? = nil
  ) -> Data {
    let name = Data("file".utf8)
    let extra = extraType.map { littleEndian(UInt32($0)) } ?? Data()
    let header =
      fields([20, 0, 8, 0, 0])
      + littleEndian(crc) + littleEndian(UInt32(compressed.count))
      + littleEndian(UInt32(declaredSize)) + fields([name.count, extra.count])
    let local = littleEndian(0x0403_4b50) + header + name + extra + compressed
    let central =
      littleEndian(0x0201_4b50) + fields([20]) + header
      + Data(count: 14) + name + extra
    let end =
      littleEndian(0x0605_4b50) + fields([0, 0, 1, 1])
      + littleEndian(UInt32(central.count)) + littleEndian(UInt32(local.count)) + fields([0])
    return local + central + end
  }

  private func fields(_ values: [Int]) -> Data {
    Data(values.flatMap { littleEndian(UInt32($0)).prefix(2) })
  }

  private func gzip(_ data: Data, name: Data? = nil, includeOptions: Bool = false) throws -> Data {
    let flags: UInt8 = name == nil ? 0 : (includeOptions ? 30 : 8)
    var header = Data([0x1f, 0x8b, 8, flags, 0, 0, 0, 0, 0, 255])
    if let name {
      if includeOptions { header.append(contentsOf: [4, 0, 88, 89, 0, 0]) }
      header += name + Data([0])
      if includeOptions {
        header += Data("comment".utf8) + Data([0])
        header += littleEndian(checksum(header)).prefix(2)
      }
    }
    // compress2 supplies an RFC 1950 wrapper. A gzip member uses just its DEFLATE blocks.
    var encodedSize = compressBound(uLong(data.count))
    var encoded = [UInt8](repeating: 0, count: Int(encodedSize))
    let status = data.withUnsafeBytes {
      compress2(
        &encoded, &encodedSize, $0.bindMemory(to: Bytef.self).baseAddress, uLong(data.count),
        Z_DEFAULT_COMPRESSION)
    }
    XCTAssertEqual(status, Z_OK)
    let deflate = Data(encoded[2..<Int(encodedSize) - 4])
    return header + deflate + littleEndian(checksum(data)) + littleEndian(UInt32(data.count))
  }

  private func checksum(_ data: Data) -> UInt32 {
    data.withUnsafeBytes {
      UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)))
    }
  }

  private func littleEndian(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
  }

  private func changed(_ data: Data, _ offset: Int, _ byte: UInt8) -> Data {
    var copy = data
    copy[offset] = byte
    return copy
  }

  private func padded(_ block: Data) -> Data {
    block + Data(count: 512 - block.count)
  }

  // Fixtures produced by Python zipfile and tarfile (USTAR_FORMAT).
  private let normalZip = Data(
    base64Encoded: """
      UEsDBBQAAAAAAAAAIQAAAAAAAAAAAAAAAAAIAAAAcmVwb3J0cy9QSwMEFAAACAAAAAAhAMN2C/EGAAAABgAAABEAAABy
      ZXBvcnRzL2NhZsOpLnR4dHNhbXBsZVBLAwQUAAAACAAAACEABxC7HwcAAAAFAAAACQAAAGJyaWVmLnR4dEsqykxNAwBQ
      SwECFAMUAAAAAAAAACEAAAAAAAAAAAAAAAAACAAAAAAAAAAAABAA7UEAAAAAcmVwb3J0cy9QSwECFAMUAAAIAAAAACEA
      w3YL8QYAAAAGAAAAEQAAAAAAAAAAAAAAgAEmAAAAcmVwb3J0cy9jYWbDqS50eHRQSwECFAMUAAAACAAAACEABxC7HwcA
      AAAFAAAACQAAAAAAAAAAAAAAgAFbAAAAYnJpZWYudHh0UEsFBgAAAAADAAMArAAAAIkAAAAAAA==
      """, options: .ignoreUnknownCharacters)!

  private let streamingZip = Data(
    base64Encoded: """
      UEsDBBQACAAAAAAAIQAAAAAAAAAAAAAAAAAIAAAAcmVwb3J0cy9QSwcIAAAAAAAAAAAAAAAAUEsDBBQACAgAAAAAIQAA
      AAAAAAAAAAAAAAARAAAAcmVwb3J0cy9jYWbDqS50eHRzYW1wbGVQSwcIw3YL8QYAAAAGAAAAUEsDBBQACAAIAAAAIQAA
      AAAAAAAAAAAAAAAJAAAAYnJpZWYudHh0SyrKTE0DAFBLBwgHELsfBwAAAAUAAABQSwECFAMUAAgAAAAAACEAAAAAAAAA
      AAAAAAAACAAAAAAAAAAAABAA7UEAAAAAcmVwb3J0cy9QSwECFAMUAAgIAAAAACEAw3YL8QYAAAAGAAAAEQAAAAAAAAAA
      AAAAgAE2AAAAcmVwb3J0cy9jYWbDqS50eHRQSwECFAMUAAgACAAAACEABxC7HwcAAAAFAAAACQAAAAAAAAAAAAAAgAF7
      AAAAYnJpZWYudHh0UEsFBgAAAAADAAMArAAAALkAAAAAAA==
      """, options: .ignoreUnknownCharacters)!

  private let duplicateZip = Data(
    base64Encoded: """
      UEsDBBQAAAAAAAAAIQDDdgvxBgAAAAYAAAAKAAAAc2FtcGxlLnR4dHNhbXBsZVBLAwQUAAAAAAAAACEAw3YL8QYAAAAG
      AAAACgAAAHNhbXBsZS50eHRzYW1wbGVQSwECFAMUAAAAAAAAACEAw3YL8QYAAAAGAAAACgAAAAAAAAAAAAAAgAEAAAAA
      c2FtcGxlLnR4dFBLAQIUAxQAAAAAAAAAIQDDdgvxBgAAAAYAAAAKAAAAAAAAAAAAAACAAS4AAABzYW1wbGUudHh0UEsF
      BgAAAAACAAIAcAAAAFwAAAAAAA==
      """, options: .ignoreUnknownCharacters)!

  private let tarFolder = Data(
    base64Encoded: """
      cmVwb3J0cy8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
      AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAwMDA3NTUAMDAwMDAwMAAwMDAwMDAwADAwMDAwMDAwMDAwADAw
      MDAwMDAwMDAwADAwNzQ0MwAgNQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
      AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB1c3RhcgAwMA==
      """, options: .ignoreUnknownCharacters)!

  private let tarFile = Data(
    base64Encoded: """
      cmVwb3J0cy9jYWbDqS50eHQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
      AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAwMDA2NDQAMDAwMDAwMAAwMDAwMDAwADAwMDAwMDAwMDA2ADAw
      MDAwMDAwMDAwADAxMTUwNQAgMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
      AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB1c3RhcgAwMA==
      """, options: .ignoreUnknownCharacters)!

  private let tarLink = Data(
    base64Encoded: """
      dW5zYWZlAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
      AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAwMDA2NDQAMDAwMDAwMAAwMDAwMDAwADAwMDAwMDAwMDAwADAw
      MDAwMDAwMDAwADAxMjcwMwAgMnJlcG9ydHMvY2Fmw6kudHh0AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
      AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB1c3RhcgAwMA==
      """, options: .ignoreUnknownCharacters)!
}
