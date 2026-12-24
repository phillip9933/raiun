import CoreFoundation
import CoreGraphics
import Darwin
import Foundation

struct VaultCodecScope: Equatable, Sendable {
  private let identity: [Data]
  private let epoch: UUID

  init(
    accountID: String, server: URL, spaceID: String, rootID: String, epoch: UUID,
    rootURL: URL? = nil
  ) {
    identity = [accountID, server.absoluteString, spaceID, rootID, rootURL?.absoluteString ?? ""]
      .map { Data($0.utf8) }
    self.epoch = epoch
  }

  var biometricBinding: Data? {
    // The epoch remains in-process. The frame binds the saved record to the
    // same account, server and freshly verified DAV root across launches.
    guard identity.allSatisfy({ !$0.isEmpty && $0.count <= 4_096 }) else { return nil }
    var frame = Data("raiun.vault.biometry.v1".utf8)
    for component in identity {
      var length = UInt32(component.count).bigEndian
      withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
      frame.append(component)
    }
    return frame.count <= 4_096 ? frame : nil
  }
}

enum VaultCodecError: Error, Equatable, Sendable {
  case unavailable, wrongPasswordOrProof, invalidName, invalidContent, invalidInput, internalFailure
}

/// A synchronous borrowed view. Any copy of its individual bytes belongs to the consumer.
struct VaultContentBytes: ~Copyable {
  private let bytes: UnsafeRawBufferPointer

  fileprivate init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

  var count: Int { bytes.count }
  subscript(index: Int) -> UInt8 { bytes[index] }

  /// The consumer must synchronously render into independent bitmap storage.
  /// The CFData borrows the codec output until the consumer returns.
  func withBorrowedImageData(_ render: (CFData) -> CGImage?) -> CGImage? {
    withBorrowedCoreGraphicsData(render)
  }

  /// The parser and provider must be destroyed inside the callback.
  func withBorrowedPDFData(
    _ render: (CFData) -> (bitmap: CGImage, pageCount: Int)?
  ) -> (bitmap: CGImage, pageCount: Int)? {
    withBorrowedCoreGraphicsData(render)
  }

  private func withBorrowedCoreGraphicsData<Output>(_ render: (CFData) -> Output?) -> Output? {
    guard let source = bytes.bindMemory(to: UInt8.self).baseAddress else { return nil }
    let length = bytes.count
    return autoreleasepool {
      guard
        let input = CFDataCreateWithBytesNoCopy(
          kCFAllocatorDefault, source, length, kCFAllocatorNull)
      else { return nil }
      return render(input)
    }
  }

  func editorBytes() throws -> Data {
    _ = try plainText()
    return Data(bytes)
  }

  func plainText() throws -> String {
    guard bytes.allSatisfy({ $0 >= 32 || $0 == 9 || $0 == 10 || $0 == 13 }),
      let text = String(bytes: bytes, encoding: .utf8)
    else {
      throw VaultCodecError.invalidContent
    }
    return text
  }
}

/// One owner serves one admitted epoch. The app still owns server, vault-root
/// and scene admission. It must revoke that admission before awaiting seal.
actor VaultCodecOwner {
  static let maximumMediaBytes = 32 * 1_024 * 1_024
  nonisolated static let biometricWrappingKeyBytes = 32
  nonisolated static let biometricEnvelopeLimit = 4_487
  private let scope: VaultCodecScope
  private var handle: Handle?
  private var sealed = false

  init(scope: VaultCodecScope) { self.scope = scope }

  func makeIntegrityProof(password: consuming [UInt8], scope: VaultCodecScope) throws -> Data {
    var bytes = password
    defer { Self.wipe(&bytes) }
    try require(scope)
    guard handle == nil, (1...4_096).contains(bytes.count) else {
      throw VaultCodecError.invalidInput
    }
    var proof = [UInt8](repeating: 0, count: 256)
    var written: UInt32 = 0
    let status = bytes.withUnsafeMutableBufferPointer { password in
      proof.withUnsafeMutableBufferPointer { output in
        raiun_vault_make_integrity_proof(
          password.baseAddress, UInt32(password.count), output.baseAddress,
          UInt32(output.count), &written)
      }
    }
    try checkStatus(status)
    try require(scope)
    guard (1...proof.count).contains(Int(written)) else { throw VaultCodecError.internalFailure }
    return Data(proof.prefix(Int(written)))
  }

  func unlock(password: consuming [UInt8], proof: Data, scope: VaultCodecScope) throws {
    var bytes = password
    defer { Self.wipe(&bytes) }
    try require(scope)
    guard handle == nil, (1...4_096).contains(bytes.count), (1...256).contains(proof.count) else {
      throw VaultCodecError.invalidInput
    }

    let pending = Handle()
    let status = bytes.withUnsafeMutableBufferPointer { buffer in
      proof.withUnsafeBytes { (token: UnsafeRawBufferPointer) in
        raiun_vault_unlock(
          buffer.baseAddress, UInt32(buffer.count),
          token.bindMemory(to: UInt8.self).baseAddress, UInt32(token.count), &pending.pointer)
      }
    }
    try checkStatus(status)
    guard pending.pointer != nil else { throw VaultCodecError.internalFailure }
    try require(scope)
    handle = pending
  }

  func sealBiometricKey(
    wrappingKey: consuming [UInt8], proof: Data, scope: VaultCodecScope
  ) throws -> Data {
    var key = wrappingKey
    defer { Self.wipe(&key) }
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    guard let binding = scope.biometricBinding, (1...256).contains(proof.count),
      key.count == Self.biometricWrappingKeyBytes
    else { throw VaultCodecError.invalidInput }
    var envelope = [UInt8](repeating: 0, count: Self.biometricEnvelopeLimit)
    var written: UInt32 = 0
    let status = key.withUnsafeMutableBufferPointer { keyBytes in
      binding.withUnsafeBytes { identity in
        proof.withUnsafeBytes { token in
          envelope.withUnsafeMutableBufferPointer { output in
            raiun_vault_seal_biometric_key(
              pointer, keyBytes.baseAddress, UInt32(keyBytes.count),
              identity.bindMemory(to: UInt8.self).baseAddress, UInt32(identity.count),
              token.bindMemory(to: UInt8.self).baseAddress, UInt32(token.count),
              output.baseAddress, UInt32(output.count), &written)
          }
        }
      }
    }
    try checkStatus(status)
    try require(scope)
    guard written > 0, Int(written) <= envelope.count else {
      throw VaultCodecError.internalFailure
    }
    return Data(envelope.prefix(Int(written)))
  }

  func openBiometricKey(
    _ envelope: Data, wrappingKey: consuming [UInt8], proof: Data, scope: VaultCodecScope
  ) throws {
    var key = wrappingKey
    defer { Self.wipe(&key) }
    try require(scope)
    guard handle == nil, let binding = scope.biometricBinding,
      (1...Self.biometricEnvelopeLimit).contains(envelope.count),
      (1...256).contains(proof.count), key.count == Self.biometricWrappingKeyBytes
    else { throw VaultCodecError.invalidInput }
    let pending = Handle()
    let status = key.withUnsafeMutableBufferPointer { keyBytes in
      envelope.withUnsafeBytes { record in
        binding.withUnsafeBytes { identity in
          proof.withUnsafeBytes { token in
            raiun_vault_open_biometric_key(
              record.bindMemory(to: UInt8.self).baseAddress, UInt32(record.count),
              keyBytes.baseAddress, UInt32(keyBytes.count),
              identity.bindMemory(to: UInt8.self).baseAddress, UInt32(identity.count),
              token.bindMemory(to: UInt8.self).baseAddress, UInt32(token.count), &pending.pointer)
          }
        }
      }
    }
    try checkStatus(status)
    guard pending.pointer != nil else { throw VaultCodecError.internalFailure }
    try require(scope)
    handle = pending
  }

  func decodeName(_ name: String, scope: VaultCodecScope) throws -> String {
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    guard (1...3_277).contains(name.utf8.count) else { throw VaultCodecError.invalidName }
    let encrypted = Array(name.utf8)
    var result = [UInt8](repeating: 0, count: 255)
    var written: UInt32 = 0
    defer { Self.wipe(&result) }
    let status = encrypted.withUnsafeBufferPointer { input in
      result.withUnsafeMutableBufferPointer { output in
        raiun_vault_decode_name(
          pointer, input.baseAddress, UInt32(input.count), output.baseAddress, UInt32(output.count),
          &written)
      }
    }
    try checkStatus(status)
    try require(scope)
    guard written > 0, Int(written) <= result.count,
      let validName = String(validating: result.prefix(Int(written)), as: UTF8.self)
    else { throw VaultCodecError.invalidName }
    return validName
  }

  func encodeName(_ name: String, scope: VaultCodecScope) throws -> String {
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    guard (1...255).contains(name.utf8.count) else { throw VaultCodecError.invalidName }
    let input = Array(name.utf8)
    var output = [UInt8](repeating: 0, count: 3_277)
    var written: UInt32 = 0
    let status = input.withUnsafeBufferPointer { input in
      output.withUnsafeMutableBufferPointer { output in
        raiun_vault_encode_name(
          pointer, input.baseAddress, UInt32(input.count), output.baseAddress, UInt32(output.count),
          &written)
      }
    }
    try checkStatus(status)
    try require(scope)
    guard written > 0, Int(written) <= output.count,
      let encoded = String(validating: output.prefix(Int(written)), as: UTF8.self)
    else { throw VaultCodecError.internalFailure }
    return encoded
  }

  /// Consumes the caller's temporary plaintext. The destination must be a new
  /// file in a private, caller-admitted staging directory. No overwrite occurs.
  func encryptContent(
    _ plaintext: inout Data, to destination: URL, scope: VaultCodecScope
  ) throws -> Int64 {
    try encryptMemory(&plaintext, to: destination, scope: scope, usesMediaLimit: false)
  }

  func encryptOnlineText(
    _ plaintext: inout Data, to destination: URL, scope: VaultCodecScope
  ) throws -> Int64 {
    try encryptMemory(&plaintext, to: destination, scope: scope, usesMediaLimit: true)
  }

  func encryptScan(
    _ plaintext: inout Data, to destination: URL, scope: VaultCodecScope
  ) throws -> Int64 {
    try encryptMemory(&plaintext, to: destination, scope: scope, usesMediaLimit: true)
  }

  private func encryptMemory(
    _ plaintext: inout Data, to destination: URL, scope: VaultCodecScope, usesMediaLimit: Bool
  ) throws -> Int64 {
    defer {
      plaintext.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        if let start = buffer.baseAddress { _ = memset_s(start, buffer.count, 0, buffer.count) }
      }
      plaintext.removeAll(keepingCapacity: false)
    }
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    let limit = usesMediaLimit ? Self.maximumMediaBytes : 262_144
    guard (1...limit).contains(plaintext.count), destination.isFileURL else {
      throw VaultCodecError.invalidInput
    }
    let path = Array(destination.path.utf8)
    guard (1...4_096).contains(path.count), path.first == 47, !path.contains(0) else {
      throw VaultCodecError.invalidInput
    }
    var written: UInt64 = 0
    let status = plaintext.withUnsafeMutableBytes { (input: UnsafeMutableRawBufferPointer) in
      path.withUnsafeBufferPointer { path in
        let encrypt = usesMediaLimit ? raiun_vault_encrypt_scan : raiun_vault_encrypt_content
        return encrypt(
          pointer, input.bindMemory(to: UInt8.self).baseAddress, UInt32(input.count),
          path.baseAddress, UInt32(path.count), &written)
      }
    }
    try checkStatus(status)
    // This file was created exclusively by this call. Do not publish it after cancellation.
    do { try require(scope) } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
    guard written <= UInt64(Int64.max) else { throw VaultCodecError.internalFailure }
    return Int64(written)
  }

  /// Borrow a stable, open regular file at offset zero. Its position and
  /// ownership remain with the caller. The destination must be a new file in
  /// an admitted private staging directory.
  func encryptFile(
    _ descriptor: Int32, expectedLength: Int64, to destination: URL, scope: VaultCodecScope
  ) throws -> Int64 {
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    guard descriptor >= 0, expectedLength >= 0, destination.isFileURL
    else { throw VaultCodecError.invalidInput }
    let path = Array(destination.path.utf8)
    guard (1...4_096).contains(path.count), path.first == 47, !path.contains(0) else {
      throw VaultCodecError.invalidInput
    }
    var written: UInt64 = 0
    let status = path.withUnsafeBufferPointer { path in
      raiun_vault_encrypt_file(
        pointer, descriptor, UInt64(expectedLength), path.baseAddress, UInt32(path.count),
        { Task<Never, Never>.isCancelled ? 1 : 0 }, &written)
    }
    if status != 0 { try Task.checkCancellation() }
    try checkStatus(status)
    do { try require(scope) } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
    guard written <= UInt64(Int64.max) else { throw VaultCodecError.internalFailure }
    return Int64(written)
  }

  /// The caller holds both descriptors exclusively and keeps the unlinked
  /// output private until it rechecks the current account, scene and vault.
  func decryptFile(
    _ ciphertext: Int32, expectedLength: Int64, to privateOutput: Int32, scope: VaultCodecScope
  ) throws -> Int64 {
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    guard ciphertext >= 0, privateOutput >= 0, ciphertext != privateOutput,
      expectedLength > 0
    else { throw VaultCodecError.invalidInput }
    var written: UInt64 = 0
    let status = raiun_vault_decrypt_file(
      pointer, ciphertext, UInt64(expectedLength), privateOutput,
      { Task<Never, Never>.isCancelled ? 1 : 0 }, &written)
    if status != 0 { try Task.checkCancellation() }
    try checkStatus(status)
    do {
      try require(scope)
      guard written == UInt64(expectedLength) else { throw VaultCodecError.internalFailure }
    } catch {
      guard Darwin.ftruncate(privateOutput, 0) == 0 else {
        throw VaultCodecError.internalFailure
      }
      throw error
    }
    return expectedLength
  }

  /// Decode the complete object using a trusted length from the admitted metadata.
  /// The consumer runs synchronously on this actor after authentication and cancellation checks.
  /// Keep it short. The app must separately recheck account and scene admission before publication.
  func withDecodedContent<Output: Sendable>(
    _ ciphertext: Data, expectedPlaintextLength: Int, scope: VaultCodecScope,
    media: Bool = false, consume: @Sendable (borrowing VaultContentBytes) throws -> Output
  ) throws -> Output {
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    let limit = media ? Self.maximumMediaBytes : 262_144
    let framedLimit = 32 + limit + 16 * (limit / 65_536)
    guard (1...limit).contains(expectedPlaintextLength),
      (1...framedLimit).contains(ciphertext.count)
    else { throw VaultCodecError.invalidInput }
    let decode = media ? raiun_vault_decode_media : raiun_vault_decode_content

    var result = [UInt8](repeating: 0, count: expectedPlaintextLength)
    defer { Self.wipe(&result) }
    var written: UInt32 = 0
    let status = ciphertext.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
      result.withUnsafeMutableBufferPointer { output in
        decode(
          pointer, input.bindMemory(to: UInt8.self).baseAddress, UInt32(input.count),
          UInt32(expectedPlaintextLength), output.baseAddress, UInt32(output.count), &written)
      }
    }
    try checkStatus(status)
    try require(scope)
    guard Int(written) == expectedPlaintextLength else { throw VaultCodecError.internalFailure }
    return try result.withUnsafeBytes { bytes in
      let content = VaultContentBytes(bytes)
      return try consume(content)
    }
  }

  /// Synchronous C operations are serialized by this actor. Sealing one epoch
  /// permanently invalidates its owner and drops the unique handle.
  func seal() {
    sealed = true
    handle = nil
  }

  private func require(_ requested: VaultCodecScope) throws {
    try Task.checkCancellation()
    guard !sealed, requested == scope else { throw VaultCodecError.unavailable }
  }

  private func checkStatus(_ value: Int32) throws {
    switch value {
    case 0: return
    case 1: throw VaultCodecError.invalidInput
    case 2: throw VaultCodecError.wrongPasswordOrProof
    case 3: throw VaultCodecError.invalidName
    case 6: throw VaultCodecError.invalidContent
    default: throw VaultCodecError.internalFailure
    }
  }

  private static func wipe(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { buffer in
      if let start = buffer.baseAddress {
        _ = memset_s(start, buffer.count, 0, buffer.count)
      }
    }
  }

  /// Actor-owned only. No raw or copied handle leaves this class or its owner.
  private final class Handle {
    var pointer: OpaquePointer?
    deinit { _ = raiun_vault_close(&pointer) }
  }
}
