import CryptoKit
import Foundation
import XCTest

@testable import Raiun

final class DraftHandoffCodecTests: XCTestCase {
  private let server = "https://example.test/cloud"
  private let drive = "personal!搵"
  private let fixtureCode = "1011-1213-1415-1617-1819-1a1b-1c1d-1e1f"
  private let fixtureName = "下書き 📝.Markdown"
  private let fixtureText = "\u{feff}one\r\n日本語 e\u{301} 🗂\n\0"

  func testOpensSharedNodeInteroperabilityVector() throws {
    // Matches Android core/sync/src/test/resources/draft-handoff-v1.properties.
    let base64 =
      "UkRIRgEQERITFBUWFxgZGhvEIucXhKktV/Rc0NuqQ8gefs4V4UL5Ye3kolx/R8emjTtCkx9jPFoW49zT6+"
      + "TReQu0HraNq+ESlQ=="
    let opened = try DraftHandoffCodec.open(
      serverURL: "https://cloud.example.invalid/subpath", driveID: "synthetic$personal!root",
      bytes: XCTUnwrap(Data(base64Encoded: base64)), code: "0001-0203-0405-0607-0809-0a0b-0c0d-0e0f"
    )
    XCTAssertEqual(Data(opened.name.utf8), Data("下書き.md".utf8))
    XCTAssertEqual(Data(opened.text.utf8), Data("# Draft\r\nRaiun · 雲 ⚡\n".utf8))
  }

  func testAndroidV1KnownAnswerPreservesExactUTF8AndAcceptsBothCodeFormats() throws {
    // Independently generated with Java JCE AES/GCM/NoPadding and opened by Android's codec.
    let bytes = try knownEnvelope()
    let padded = Data([0x00]) + bytes
    let ungrouped = fixtureCode.replacingOccurrences(of: "-", with: "")
    for code in [fixtureCode, fixtureCode.uppercased(), ungrouped, ungrouped.uppercased()] {
      XCTAssertTrue(DraftHandoffCodec.isValidCode(code))
      let opened = try open(padded.dropFirst(), code: code)
      XCTAssertEqual(Data(opened.name.utf8), Data(fixtureName.utf8))
      XCTAssertEqual(Data(opened.text.utf8), Data(fixtureText.utf8))
      XCTAssertFalse(String(reflecting: opened).contains(fixtureName))
    }
  }

  func testSealAndOpenUseIndependentKeysAndNoncesAndKeepCodeOutOfDescriptions() throws {
    let first = try seal("note.ocnote", "{}")
    let second = try seal("note.ocnote", "{}")
    XCTAssertTrue(DraftHandoffCodec.hasEnvelope(first.bytes))
    XCTAssertTrue(DraftHandoffCodec.isValidCode(first.code))
    XCTAssertEqual(first.code.count, 39)
    XCTAssertEqual(first.code, first.code.lowercased())
    XCTAssertNotEqual(first.code, second.code)
    XCTAssertNotEqual(first.bytes[5..<17], second.bytes[5..<17])
    XCTAssertFalse(String(reflecting: first).contains(first.code))
    let opened = try open(first.bytes, code: first.code)
    XCTAssertEqual(opened.name, "note.ocnote")
    XCTAssertEqual(opened.text, "{}")
    XCTAssertThrowsError(try open(first.bytes, code: second.code)) {
      XCTAssertEqual($0 as? DraftHandoffError, .authenticationFailed)
    }
  }

  func testWrongCodeWrongBindingAndAlteredAuthenticatedBytesAreRefused() throws {
    let bytes = try knownEnvelope()
    let wrongCode = "0000" + fixtureCode.dropFirst(4)
    XCTAssertTrue(DraftHandoffCodec.isValidCode(wrongCode))
    XCTAssertThrowsError(try open(bytes, code: wrongCode)) {
      XCTAssertEqual($0 as? DraftHandoffError, .authenticationFailed)
    }
    for (wrongServer, wrongDrive) in [
      (server + "/", drive),
      (server, "somebody-else"),
      (server + "p", String(drive.dropFirst())),
    ] {
      XCTAssertThrowsError(
        try DraftHandoffCodec.open(
          serverURL: wrongServer, driveID: wrongDrive, bytes: bytes, code: fixtureCode)
      ) {
        XCTAssertEqual($0 as? DraftHandoffError, .authenticationFailed)
      }
    }
    for index in [5, 17, bytes.count - 1] {
      var altered = bytes
      altered[index] ^= 1
      XCTAssertThrowsError(try open(altered, code: fixtureCode)) {
        XCTAssertEqual($0 as? DraftHandoffError, .authenticationFailed)
      }
    }
  }

  func testCodeFieldAcceptsClipboardPaddingWithoutTruncatingExtraCharacters() {
    XCTAssertEqual(DraftHandoffCodec.codeFieldInput(" \t" + fixtureCode + "\r\n"), fixtureCode)
    XCTAssertNil(DraftHandoffCodec.codeFieldInput(fixtureCode + "0"))
    XCTAssertNil(DraftHandoffCodec.codeFieldInput(String(repeating: " ", count: 129)))
    XCTAssertEqual(DraftHandoffCodec.codeFieldInput("a-b"), "a-b")
    XCTAssertEqual(DraftHandoffCodec.codeFieldInput(""), "")
  }

  func testMalformedCodesAndEnvelopesFailBeforeAuthentication() throws {
    let bytes = try knownEnvelope()
    for code in [
      "", String(fixtureCode.dropLast()), fixtureCode + "\n",
      fixtureCode.replacingOccurrences(of: "-", with: " "),
      "Ｆ" + fixtureCode.dropFirst(), "x" + fixtureCode.dropFirst(),
    ] {
      XCTAssertFalse(DraftHandoffCodec.isValidCode(code))
      XCTAssertThrowsError(try open(bytes, code: code)) {
        XCTAssertEqual($0 as? DraftHandoffError, .invalidCode)
      }
    }
    var otherVersion = bytes
    otherVersion[4] = 2
    for invalid in [otherVersion, bytes.prefix(20), Data(count: DraftHandoffCodec.maxBytes + 1)] {
      XCTAssertFalse(DraftHandoffCodec.hasEnvelope(invalid))
      XCTAssertThrowsError(try open(invalid, code: fixtureCode)) {
        XCTAssertEqual($0 as? DraftHandoffError, .invalidEnvelope)
      }
    }
  }

  func testAuthenticatedMalformedNameLengthsNamesAndUTF8AreRefused() throws {
    // Fixed Java JCE fixtures use the same synthetic key and binding as the valid vector.
    for (base64, expected) in [
      ("UkRIRgEAAQIDBAUGBwgJCgvxdRWv/o+zvZs3frA5bgYpfB6N", DraftHandoffError.invalidPayload),
      ("UkRIRgEAAQIDBAUGBwgJCgvxYRU3mc73Pvwd6GJSIB2mTVMh", .invalidPayload),
      ("UkRIRgEAAQIDBAUGBwgJCgvxf3X4LnKAl5wAaCNrcGaOMcBMizAPGqeDM6Rt", .invalidName),
      ("UkRIRgEAAQIDBAUGBwgJCgvxc9RXbmmMhoczqnXQ550q2rbGPHTjmf4=", .invalidPayload),
      ("UkRIRgEAAQIDBAUGBwgJCgvxfXq4NHjahsoA0NfDvRZQynIFrRsu7uo4jIu9", .invalidPayload),
    ] {
      let bytes = try XCTUnwrap(Data(base64Encoded: base64))
      XCTAssertTrue(DraftHandoffCodec.hasEnvelope(bytes))
      XCTAssertThrowsError(try open(bytes, code: fixtureCode)) {
        XCTAssertEqual($0 as? DraftHandoffError, expected)
      }
    }
  }

  func testAuthenticatedOversizedTextIsRefusedEvenWhenTheEnvelopeFits() throws {
    let header = Data([0x52, 0x44, 0x48, 0x46, 0x01])
    var aad = header
    for binding in [server, drive] {
      var length = UInt32(binding.utf8.count).bigEndian
      withUnsafeBytes(of: &length) { aad.append(contentsOf: $0) }
      aad.append(contentsOf: binding.utf8)
    }
    let key = SymmetricKey(data: Data(16..<32))
    let nonceBytes = Data(0..<12)
    let nonce = try AES.GCM.Nonce(data: nonceBytes)
    let name = Data("note.txt".utf8)
    let payload = Data([0, UInt8(name.count)]) + name + Data(count: 256 * 1_024 + 1)
    let box = try AES.GCM.seal(payload, using: key, nonce: nonce, authenticating: aad)
    let bytes = header + nonceBytes + box.ciphertext + box.tag
    XCTAssertTrue(DraftHandoffCodec.hasEnvelope(bytes))
    XCTAssertThrowsError(try open(bytes, code: fixtureCode)) {
      XCTAssertEqual($0 as? DraftHandoffError, .invalidPayload)
    }
  }

  func testExportValidatesAndroidNameAndByteLimits() throws {
    let name = String(repeating: "é", count: 125) + "a.txt"
    let text = String(repeating: "é", count: 131_072)
    let driveAtLimit = String(repeating: "日", count: 1_365) + "a"
    let sealed = try DraftHandoffCodec.seal(
      serverURL: server, driveID: driveAtLimit, name: name, text: text)
    XCTAssertEqual(sealed.bytes.count, DraftHandoffCodec.maxBytes)
    let opened = try DraftHandoffCodec.open(
      serverURL: server, driveID: driveAtLimit, bytes: sealed.bytes, code: sealed.code)
    XCTAssertEqual(Data(opened.name.utf8), Data(name.utf8))
    XCTAssertEqual(Data(opened.text.utf8), Data(text.utf8))
    XCTAssertThrowsError(try seal(name, text + "x")) {
      XCTAssertEqual($0 as? DraftHandoffError, .textTooLarge)
    }
    for invalidName in [
      "é" + name, "sub/note.md", "sub\\note.md", "note\0.txt", "note\r.md",
      "note\u{0085}.md", ".", "..", "note", "note.pdf",
    ] {
      XCTAssertThrowsError(try seal(invalidName, "")) {
        XCTAssertEqual($0 as? DraftHandoffError, .invalidName)
      }
    }
    for invalidDrive in ["", "\u{001c}\t\u{00a0}\u{2007}", driveAtLimit + "b"] {
      XCTAssertThrowsError(
        try DraftHandoffCodec.seal(
          serverURL: server, driveID: invalidDrive, name: "note.md", text: "")
      ) {
        XCTAssertEqual($0 as? DraftHandoffError, .invalidBinding)
      }
    }
    let empty = try seal(".txt", "")
    XCTAssertEqual(try open(empty.bytes, code: empty.code).text, "")
  }

  private func knownEnvelope() throws -> Data {
    let base64 =
      "UkRIRgEAAQIDBAUGBwgJCgvxYvBvy/tvSlH1nXc/k3KRlUY4zQxv5ICk5Cr6Pa/pkn4f1hNrqHc0YlsacP/"
      + "XrmZ/UGEfETJc8PrRG+9TP5pYkqZ5JdU="
    return try XCTUnwrap(Data(base64Encoded: base64))
  }

  private func seal(_ name: String, _ text: String) throws -> SealedDraftHandoff {
    try DraftHandoffCodec.seal(serverURL: server, driveID: drive, name: name, text: text)
  }

  private func open(_ bytes: Data, code: String) throws -> OpenedDraftHandoff {
    try DraftHandoffCodec.open(serverURL: server, driveID: drive, bytes: bytes, code: code)
  }
}
