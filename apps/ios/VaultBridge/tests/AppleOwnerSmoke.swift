import Foundation

private enum SmokeFailure: Error {
  case missingFixture, incorrectName, incorrectContent, acceptedCorruptContent
  case acceptedWrongEpoch, reusedSealedOwner
}

@main
struct AppleOwnerSmoke {
  static func main() async throws {
    guard CommandLine.arguments.count == 2 else { throw SmokeFailure.missingFixture }
    let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
    let token = try String(contentsOf: fixture, encoding: .utf8)
    let proof = Data(token.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    let server = URL(string: "https://vault.example.invalid")!
    let scope = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID())
    let owner = VaultCodecOwner(scope: scope)
    try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
    let ciphertext = "ap8un5letkkhetgjpn9528qi4c"
    let clear = try await owner.decodeName(ciphertext, scope: scope)
    guard clear == "école.txt" else { throw SmokeFailure.incorrectName }

    let contentFixture = fixture.deletingLastPathComponent().appendingPathComponent("web-1.bin")
    let encrypted = try Data(contentsOf: contentFixture)
    try await owner.withDecodedContent(encrypted, expectedPlaintextLength: 1, scope: scope) {
      (content: borrowing VaultContentBytes) in
      guard content.count == 1, content[0] == 7 else { throw SmokeFailure.incorrectContent }
    }
    var corrupt = encrypted
    corrupt[corrupt.count - 1] ^= 1
    do {
      try await owner.withDecodedContent(corrupt, expectedPlaintextLength: 1, scope: scope) { _ in
        throw SmokeFailure.acceptedCorruptContent
      }
      throw SmokeFailure.acceptedCorruptContent
    } catch VaultCodecError.invalidContent {}

    let otherEpoch = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID())
    do {
      _ = try await owner.decodeName(ciphertext, scope: otherEpoch)
      throw SmokeFailure.acceptedWrongEpoch
    } catch VaultCodecError.unavailable {}

    await owner.seal()
    do {
      _ = try await owner.decodeName(ciphertext, scope: scope)
      throw SmokeFailure.reusedSealedOwner
    } catch VaultCodecError.unavailable {}
    do {
      try await owner.withDecodedContent(encrypted, expectedPlaintextLength: 1, scope: scope) { _ in
        throw SmokeFailure.reusedSealedOwner
      }
      throw SmokeFailure.reusedSealedOwner
    } catch VaultCodecError.unavailable {}
    do {
      try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
      throw SmokeFailure.reusedSealedOwner
    } catch VaultCodecError.unavailable {}
  }
}
