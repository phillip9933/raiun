import CryptoKit
import Foundation

struct SealedDraftHandoff: CustomStringConvertible, CustomDebugStringConvertible {
  let bytes: Data
  let code: String

  var description: String { "SealedDraftHandoff" }
  var debugDescription: String { description }
}

struct OpenedDraftHandoff: CustomStringConvertible, CustomDebugStringConvertible {
  let name: String
  let text: String

  var description: String { "OpenedDraftHandoff" }
  var debugDescription: String { description }
}

enum DraftHandoffError: Error, Equatable {
  case invalidEnvelope
  case invalidBinding
  case invalidCode
  case authenticationFailed
  case invalidPayload
  case invalidName
  case textTooLarge
}

/// Android's RDHF v1 envelope is header, nonce, ciphertext, then authentication tag.
/// The exact server URL and stable Personal drive ID are length-prefixed in the AAD.
enum DraftHandoffCodec {
  private static let header = Data([0x52, 0x44, 0x48, 0x46, 0x01])
  private static let nonceBytes = 12
  private static let tagBytes = 16
  private static let keyBytes = 16
  private static let nameLengthBytes = 2
  private static let maxNameBytes = 255
  private static let maxBindingBytes = 4_096
  private static let maxTextBytes = 256 * 1_024
  private static let payloadOffset = header.count + nonceBytes
  private static let minBytes = payloadOffset + tagBytes + nameLengthBytes + 1
  static let maxBytes = payloadOffset + tagBytes + nameLengthBytes + maxNameBytes + maxTextBytes

  private static let supportedExtensions: Set<String> = ["txt", "md", "markdown", "ocnote"]
  private static let hexDigits = Array("0123456789abcdef".utf8)
  private static let separator: UInt8 = 0x2d
  private static let ungroupedCodeLength = keyBytes * 2
  private static let groupedCodeLength = ungroupedCodeLength + keyBytes / 2 - 1

  static func hasEnvelope(_ bytes: Data) -> Bool {
    (minBytes...maxBytes).contains(bytes.count) && bytes.starts(with: header)
  }

  static func isValidCode(_ code: String) -> Bool {
    (try? decodeCode(code)) != nil
  }

  /// Trim clipboard padding at the field boundary. Never truncate an
  /// overlong paste into a different valid key or clear the existing input.
  static func codeFieldInput(_ value: String) -> String? {
    guard value.utf8.prefix(129).count <= 128 else { return nil }
    let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return input.utf8.count <= groupedCodeLength ? input : nil
  }

  static func seal(
    serverURL: String, driveID: String, name: String, text: String
  ) throws -> SealedDraftHandoff {
    let aad = try authenticationData(serverURL: serverURL, driveID: driveID)
    try validateName(name)
    let textLength = text.utf8.prefix(maxTextBytes + 1).count
    guard textLength <= maxTextBytes else { throw DraftHandoffError.textTooLarge }
    let nameLength = name.utf8.count
    var payload = Data(capacity: nameLengthBytes + nameLength + textLength)
    defer { payload.resetBytes(in: payload.indices) }
    payload.append(UInt8(nameLength >> 8))
    payload.append(UInt8(truncatingIfNeeded: nameLength))
    payload.append(contentsOf: name.utf8)
    payload.append(contentsOf: text.utf8)

    let key = SymmetricKey(size: .bits128)
    let sealed = try AES.GCM.seal(payload, using: key, authenticating: aad)
    var bytes = header
    sealed.nonce.withUnsafeBytes { bytes.append(contentsOf: $0) }
    bytes.append(sealed.ciphertext)
    bytes.append(sealed.tag)
    return SealedDraftHandoff(bytes: bytes, code: formatCode(key))
  }

  static func open(
    serverURL: String, driveID: String, bytes: Data, code: String
  ) throws -> OpenedDraftHandoff {
    guard hasEnvelope(bytes) else { throw DraftHandoffError.invalidEnvelope }
    let aad = try authenticationData(serverURL: serverURL, driveID: driveID)
    let key = try decodeCode(code)
    let nonceStart = bytes.startIndex + header.count
    let ciphertextStart = bytes.startIndex + payloadOffset
    let tagStart = bytes.endIndex - tagBytes
    let nonce = try AES.GCM.Nonce(data: bytes[nonceStart..<ciphertextStart])
    let sealed = try AES.GCM.SealedBox(
      nonce: nonce, ciphertext: bytes[ciphertextStart..<tagStart], tag: bytes[tagStart...])
    var payload: Data
    do {
      payload = try AES.GCM.open(sealed, using: key, authenticating: aad)
    } catch {
      throw DraftHandoffError.authenticationFailed
    }
    defer { payload.resetBytes(in: payload.indices) }
    return try decodePayload(payload)
  }

  private static func authenticationData(serverURL: String, driveID: String) throws -> Data {
    var aad = header
    for binding in [serverURL, driveID] {
      let length = binding.utf8.prefix(maxBindingBytes + 1).count
      guard length <= maxBindingBytes,
        binding.unicodeScalars.contains(where: { !isAndroidWhitespace($0) })
      else {
        throw DraftHandoffError.invalidBinding
      }
      var wireLength = UInt32(length).bigEndian
      withUnsafeBytes(of: &wireLength) { aad.append(contentsOf: $0) }
      aad.append(contentsOf: binding.utf8)
    }
    return aad
  }

  private static func isAndroidWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    // Kotlin/JVM isBlank combines Java's whitespace and space-character categories.
    switch scalar.value {
    case 0x09...0x0d, 0x1c...0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f,
      0x205f, 0x3000:
      return true
    default:
      return false
    }
  }

  private static func decodePayload(_ payload: Data) throws -> OpenedDraftHandoff {
    guard payload.count >= nameLengthBytes else { throw DraftHandoffError.invalidPayload }
    let start = payload.startIndex
    let nameLength = Int(payload[start]) << 8 | Int(payload[start + 1])
    let nameStart = start + nameLengthBytes
    let textStart = nameStart + nameLength
    guard (1...maxNameBytes).contains(nameLength),
      (0...maxTextBytes).contains(payload.endIndex - textStart),
      let name = String(validating: payload[nameStart..<textStart], as: UTF8.self),
      let text = String(validating: payload[textStart...], as: UTF8.self)
    else {
      throw DraftHandoffError.invalidPayload
    }
    try validateName(name)
    return OpenedDraftHandoff(name: name, text: text)
  }

  private static func validateName(_ name: String) throws {
    let utf8 = name.utf8
    guard utf8.prefix(maxNameBytes + 1).count <= maxNameBytes,
      !name.unicodeScalars.contains(where: { isForbiddenNameScalar($0) }),
      let dot = utf8.lastIndex(of: 0x2e)
    else {
      throw DraftHandoffError.invalidName
    }
    let suffix = String(decoding: utf8[utf8.index(after: dot)...], as: UTF8.self).lowercased()
    guard supportedExtensions.contains(suffix) else { throw DraftHandoffError.invalidName }
  }

  private static func isForbiddenNameScalar(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x00...0x1f, 0x2f, 0x5c, 0x7f...0x9f:
      return true
    default:
      return false
    }
  }

  private static func formatCode(_ key: SymmetricKey) -> String {
    var characters = Data(capacity: groupedCodeLength)
    defer { characters.resetBytes(in: characters.indices) }
    key.withUnsafeBytes { keyBytes in
      for (index, byte) in keyBytes.enumerated() {
        if index > 0 && index.isMultiple(of: 2) { characters.append(separator) }
        characters.append(hexDigits[Int(byte >> 4)])
        characters.append(hexDigits[Int(byte & 0x0f)])
      }
    }
    return String(decoding: characters, as: UTF8.self)
  }

  private static func decodeCode(_ code: String) throws -> SymmetricKey {
    var characters = Data(code.utf8.prefix(groupedCodeLength + 1))
    defer { characters.resetBytes(in: characters.indices) }
    let grouped = characters.count == groupedCodeLength
    guard grouped || characters.count == ungroupedCodeLength else {
      throw DraftHandoffError.invalidCode
    }
    var rawKey = Data(count: keyBytes)
    defer { rawKey.resetBytes(in: rawKey.indices) }
    var offset = 0
    for index in rawKey.indices {
      if grouped && index > 0 && index.isMultiple(of: 2) {
        guard characters[offset] == separator else { throw DraftHandoffError.invalidCode }
        offset += 1
      }
      let upper = try hexValue(characters[offset])
      let lower = try hexValue(characters[offset + 1])
      rawKey[index] = (upper << 4) | lower
      offset += 2
    }
    return SymmetricKey(data: rawKey)
  }

  private static func hexValue(_ byte: UInt8) throws -> UInt8 {
    switch byte {
    case 0x30...0x39: return byte - 0x30
    case 0x41...0x46: return byte - 0x41 + 10
    case 0x61...0x66: return byte - 0x61 + 10
    default: throw DraftHandoffError.invalidCode
    }
  }
}
