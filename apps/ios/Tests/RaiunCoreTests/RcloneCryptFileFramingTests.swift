import Foundation
import XCTest

@testable import RaiunCore

final class RcloneCryptFileFramingTests: XCTestCase {
  func testPinnedRcloneAndWebFixtureHeadersAndLengths() throws {
    // Header prefixes of the existing Android synthetic oracle files. No decryption is tested.
    // rclone-v1.75.1/manifest.json and web-v8/manifest.json record full ciphertext hashes.
    let lengths: [(Int64, Int64)] = [
      (0, 32), (1, 49), (65_535, 65_583), (65_536, 65_584), (65_537, 65_601),
    ]
    let rcloneHeaders = [
      "UkNMT05FAAAhCl6nHYtqJSym+/4mu6+FrrKjJycjyDg=",
      "UkNMT05FAAAVXjszqla4zl3WRsKol+ioVkyZL0FOce8=",
      "UkNMT05FAADNlWseYun2wA5NFb7a+0SKmLXG9BNITVY=",
      "UkNMT05FAADdJSt/XqMb2FTjOmayuuFv8pPGfqqfoi0=",
      "UkNMT05FAABEvRCT31n8AxZB7fTVAwghxxuW4/0+GA4=",
    ]
    let webHeader = try XCTUnwrap(
      Data(base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxg="))
    XCTAssertEqual(
      try RcloneCryptFileFraming.parseHeader(webHeader).nonce, Data((1...24).map { UInt8($0) }))
    for (index, lengths) in lengths.enumerated() {
      let header = try XCTUnwrap(Data(base64Encoded: rcloneHeaders[index]))
      XCTAssertEqual(
        try RcloneCryptFileFraming.parseHeader(header).nonce, Data(header.dropFirst(8)))
      XCTAssertEqual(
        try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: lengths.0), lengths.1)
      XCTAssertEqual(
        try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: lengths.1), lengths.0)
    }
  }

  func testHeaderRequiresExactly32BytesAndEveryMagicByte() throws {
    let header =
      Data([0x52, 0x43, 0x4c, 0x4f, 0x4e, 0x45, 0, 0]) + Data((1...24).map { UInt8($0) })
    for size in 0..<32 {
      XCTAssertThrowsError(try RcloneCryptFileFraming.parseHeader(Data(header.prefix(size)))) {
        XCTAssertEqual($0 as? RcloneCryptFramingError, .invalidHeaderLength)
      }
    }
    for extra in [1, 17] {
      XCTAssertThrowsError(
        try RcloneCryptFileFraming.parseHeader(header + Data(repeating: 0, count: extra))
      ) { XCTAssertEqual($0 as? RcloneCryptFramingError, .invalidHeaderLength) }
    }
    for index in 0..<8 {
      var changed = header
      changed[index] ^= 1
      XCTAssertThrowsError(try RcloneCryptFileFraming.parseHeader(changed)) {
        XCTAssertEqual($0 as? RcloneCryptFramingError, .badMagic)
      }
    }
  }

  func testNonceIsOpaqueAndHeaderParsingHandlesNonzeroDataIndices() throws {
    let header = Data([0x52, 0x43, 0x4c, 0x4f, 0x4e, 0x45, 0, 0]) + Data(repeating: 0, count: 24)
    let prefixed = Data(repeating: 0xff, count: 3) + header
    let slice = prefixed.dropFirst(3)
    XCTAssertEqual(
      try RcloneCryptFileFraming.parseHeader(slice).nonce, Data(repeating: 0, count: 24))
    // Shape alone cannot establish that this all-zero nonce was generated safely.
    XCTAssertEqual(try RcloneCryptFileFraming.parseHeader(header).nonce.count, 24)
  }

  func testEmptyExactAndPartialBlockGeometry() throws {
    let cases: [(Int64, Int64)] = [
      (0, 32), (1, 49), (65_535, 65_583), (65_536, 65_584), (65_537, 65_601),
      (131_071, 131_135), (131_072, 131_136), (131_073, 131_153),
      (1_048_576, 1_048_864),
    ]
    for (plain, encoded) in cases {
      XCTAssertEqual(try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: plain), encoded)
      XCTAssertEqual(try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: encoded), plain)
    }
  }

  func testTruncatedHeaderAndTagOnlyFinalBlocksAreRefused() throws {
    for size in Int64(0)..<32 {
      XCTAssertThrowsError(try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: size)) {
        XCTAssertEqual($0 as? RcloneCryptFramingError, .truncatedHeader)
      }
    }
    for completeBlocks in Int64(0)...2 {
      let boundary = 32 + completeBlocks * 65_552
      for tail in Int64(1)...16 {
        XCTAssertThrowsError(
          try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: boundary + tail)
        ) { XCTAssertEqual($0 as? RcloneCryptFramingError, .truncatedBlock) }
      }
      XCTAssertEqual(
        try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: boundary),
        completeBlocks * 65_536)
      XCTAssertEqual(
        try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: boundary + 17),
        completeBlocks * 65_536 + 1)
    }
  }

  func testSizeShapeCannotDetectCompleteOrPartialTrailingRemoval() throws {
    let original: Int64 = 131_136
    // Removing a whole final block leaves a legal one-block size; even header-only is legal.
    XCTAssertEqual(
      try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: original - 65_552), 65_536)
    XCTAssertEqual(
      try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: original - 2 * 65_552), 0)
    // Removing one byte can also leave a legal shorter final payload. No tag is checked here.
    XCTAssertEqual(
      try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: original - 1), 131_071)
  }

  func testNegativeSizesAndForwardOverflowAreRefusedWithoutWrapping() throws {
    for size in [Int64.min, -1] {
      XCTAssertThrowsError(try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: size)) {
        XCTAssertEqual($0 as? RcloneCryptFramingError, .negativeSize)
      }
      XCTAssertThrowsError(try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: size)) {
        XCTAssertEqual($0 as? RcloneCryptFramingError, .negativeSize)
      }
    }
    // Largest payload whose canonical framing fits in a signed 64-bit length.
    let largestPlain: Int64 = 9_221_120_786_662_719_439
    XCTAssertEqual(RcloneCryptFileFraming.maximumFilePlaintextSize, largestPlain)
    XCTAssertEqual(
      try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: largestPlain), Int64.max)
    XCTAssertEqual(
      try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: .max), largestPlain)
    for size in [largestPlain + 1, Int64.max - 65_536, Int64.max] {
      XCTAssertThrowsError(try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: size)) {
        XCTAssertEqual($0 as? RcloneCryptFramingError, .sizeOverflow)
      }
    }
  }

  func testPhotoStagingBudgetIncludesBothFilesAndRejectsOverflow() throws {
    let original: Int64 = 512 * 1_024 * 1_024 + 1
    let framed = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: original)
    XCTAssertTrue(
      VaultTransferStorage.fitsOriginalAndCiphertext(original, budget: original + framed))
    XCTAssertFalse(
      VaultTransferStorage.fitsOriginalAndCiphertext(original, budget: original + framed - 1))
    XCTAssertFalse(VaultTransferStorage.fitsOriginalAndCiphertext(.max, budget: .max))
    XCTAssertFalse(
      VaultTransferStorage.fitsOriginalAndCiphertext(
        RcloneCryptFileFraming.maximumFilePlaintextSize, budget: .max))
  }
}
