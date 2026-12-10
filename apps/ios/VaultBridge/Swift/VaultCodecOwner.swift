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
  nonisolated static let biometricWrappingKeyBytes = 32
  nonisolated static let biometricEnvelopeLimit = 4_487
  private let scope: VaultCodecScope
  private var handle: Handle?
  private var sealed = false

  init(scope: VaultCodecScope) { self.scope = scope }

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

  /// Decode the complete object using a trusted length from the admitted metadata.
  /// The consumer runs synchronously on this actor after authentication and cancellation checks.
  /// Keep it short. The app must separately recheck account and scene admission before publication.
  func withDecodedContent<Output: Sendable>(
    _ ciphertext: Data, expectedPlaintextLength: Int, scope: VaultCodecScope,
    consume: @Sendable (borrowing VaultContentBytes) throws -> Output
  ) throws -> Output {
    try require(scope)
    guard let pointer = handle?.pointer else { throw VaultCodecError.unavailable }
    guard (1...131_072).contains(expectedPlaintextLength), (1...131_136).contains(ciphertext.count)
    else { throw VaultCodecError.invalidInput }

    var result = [UInt8](repeating: 0, count: expectedPlaintextLength)
    defer { Self.wipe(&result) }
    var written: UInt32 = 0
    let status = ciphertext.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
      result.withUnsafeMutableBufferPointer { output in
        raiun_vault_decode_content(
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
