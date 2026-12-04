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
    do {
      _ = try await owner.decodeName(encodedName, scope: replacement)
      XCTFail("A replacement epoch used the original codec")
    } catch VaultCodecError.unavailable {}
    await owner.seal()
    do {
      _ = try await owner.decodeName(encodedName, scope: scope)
      XCTFail("A sealed owner decoded data")
    } catch VaultCodecError.unavailable {}
  }
}
