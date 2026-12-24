import Foundation

private enum SmokeFailure: Error {
  case missingFixture, incorrectName, incorrectContent, acceptedCorruptContent
  case acceptedWrongEpoch, reusedSealedOwner, acceptedWrongBiometricRoot
}

@main
struct AppleOwnerSmoke {
  static func main() async throws {
    guard CommandLine.arguments.count == 2 else { throw SmokeFailure.missingFixture }
    let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
    let token = try String(contentsOf: fixture, encoding: .utf8)
    let proof = Data(token.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    let server = URL(string: "https://vault.example.invalid")!
    let root = server.appendingPathComponent("dav/spaces/space")
    let scope = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID(),
      rootURL: root)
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

    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: stage) }
    guard try await owner.encodeName(clear, scope: scope) == ciphertext
    else { throw SmokeFailure.incorrectName }
    let expectedText = Data("# Draft\nVerified writer".utf8)
    var input = expectedText
    let destination = stage.appendingPathComponent("encrypted")
    let length = try await owner.encryptContent(&input, to: destination, scope: scope)
    let written = try Data(contentsOf: destination)
    guard input.isEmpty, written.count == length else { throw SmokeFailure.incorrectContent }
    let decoded = try await owner.withDecodedContent(
      written, expectedPlaintextLength: expectedText.count, scope: scope
    ) { (content: borrowing VaultContentBytes) in
      try content.editorBytes()
    }
    guard decoded == expectedText else { throw SmokeFailure.incorrectContent }

    let plainFixture = stage.appendingPathComponent("synthetic-input")
    try expectedText.write(to: plainFixture)
    let source = try FileHandle(forReadingFrom: plainFixture)
    defer { try? source.close() }
    let streamed = stage.appendingPathComponent("streamed")
    let streamLength = try await owner.encryptFile(
      source.fileDescriptor, expectedLength: Int64(expectedText.count), to: streamed, scope: scope)
    let streamBytes = try Data(contentsOf: streamed)
    guard streamBytes.count == streamLength, try source.offset() == 0
    else { throw SmokeFailure.incorrectContent }
    let streamDecoded = try await owner.withDecodedContent(
      streamBytes, expectedPlaintextLength: expectedText.count, scope: scope
    ) { (content: borrowing VaultContentBytes) in
      try content.editorBytes()
    }
    guard streamDecoded == expectedText else { throw SmokeFailure.incorrectContent }

    let encryptedStream = try FileHandle(forReadingFrom: streamed)
    defer { try? encryptedStream.close() }
    let unpublished = stage.appendingPathComponent("unpublished")
    try Data().write(to: unpublished, options: .withoutOverwriting)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: unpublished.path)
    let privatePlaintext = try FileHandle(forUpdating: unpublished)
    defer { try? privatePlaintext.close() }
    try FileManager.default.removeItem(at: unpublished)
    let plaintextLength = try await owner.decryptFile(
      encryptedStream.fileDescriptor, expectedLength: Int64(expectedText.count),
      to: privatePlaintext.fileDescriptor, scope: scope)
    guard plaintextLength == expectedText.count, try encryptedStream.offset() == 0,
      try privatePlaintext.offset() == 0, try privatePlaintext.readToEnd() == expectedText
    else { throw SmokeFailure.incorrectContent }

    let wrappingKey = [UInt8](repeating: 123, count: VaultCodecOwner.biometricWrappingKeyBytes)
    let envelope = try await owner.sealBiometricKey(
      wrappingKey: wrappingKey, proof: proof, scope: scope)
    let otherEpoch = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID(),
      rootURL: root)
    let otherRoot = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID(),
      rootURL: root.appendingPathComponent("other"))
    let rejected = VaultCodecOwner(scope: otherRoot)
    do {
      try await rejected.openBiometricKey(
        envelope, wrappingKey: wrappingKey, proof: proof, scope: otherRoot)
      throw SmokeFailure.acceptedWrongBiometricRoot
    } catch VaultCodecError.wrongPasswordOrProof {}
    let reopened = VaultCodecOwner(scope: otherEpoch)
    try await reopened.openBiometricKey(
      envelope, wrappingKey: wrappingKey, proof: proof, scope: otherEpoch)
    guard try await reopened.decodeName(ciphertext, scope: otherEpoch) == clear
    else { throw SmokeFailure.incorrectName }
    await reopened.seal()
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
