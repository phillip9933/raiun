import Foundation
import XCTest

@testable import Raiun

final class LinkedVaultOwnerTests: XCTestCase {
  func testLinkedCodecAuthenticatesThePublicWebFixtureAndSealsItsScope() async throws {
    let server = URL(string: "https://vault.example.invalid")!
    let scope = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID())
    let replacement = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID())
    let owner = VaultCodecOwner(scope: scope)
    // This synthetic proof and filename also run in the standalone Apple SDK smoke.
    let proof = Data(
      "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
        .utf8)
    let encodedName = "ap8un5letkkhetgjpn9528qi4c"
    try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
    let name = try await owner.decodeName(encodedName, scope: scope)
    XCTAssertEqual(name, "école.txt")
    let ciphertext = try XCTUnwrap(
      Data(base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ=="))
    let firstByte = try await owner.withDecodedContent(
      ciphertext, expectedPlaintextLength: 1, scope: scope
    ) { (content: borrowing VaultContentBytes) in
      content[0]
    }
    XCTAssertEqual(firstByte, 7)
    do {
      _ = try await owner.withDecodedContent(ciphertext, expectedPlaintextLength: 1, scope: scope) {
        (content: borrowing VaultContentBytes) in
        try content.plainText()
      }
      XCTFail("Binary fixture was accepted as a text preview")
    } catch VaultCodecError.invalidContent {}
    do {
      _ = try await owner.decodeName(encodedName, scope: replacement)
      XCTFail("A replacement epoch used the original codec")
    } catch VaultCodecError.unavailable {}
    await owner.seal()
    do {
      _ = try await owner.decodeName(encodedName, scope: scope)
      XCTFail("A sealed owner decoded data")
    } catch VaultCodecError.unavailable {}
    do {
      try await owner.withDecodedContent(ciphertext, expectedPlaintextLength: 1, scope: scope) {
        _ in
        XCTFail("A sealed owner returned decrypted content")
      }
      XCTFail("A sealed owner admitted content decoding")
    } catch VaultCodecError.unavailable {}
  }
}
