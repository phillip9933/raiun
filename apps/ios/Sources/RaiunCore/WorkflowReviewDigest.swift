import CoreFoundation
import CryptoKit
import Foundation

enum WorkflowReviewDigest {
  static func actions(target: String) -> [String: Any] {
    ["target": target, "addTags": [String]()]
  }

  static func canonical(_ value: Any) throws -> Data {
    var bytes = Data()
    try append(value, to: &bytes, depth: 0)
    return bytes
  }

  static func digest(bundle: Data, target: String, policy: [String: String]) throws -> String {
    // The bundle is already in this same canonical representation.
    var bytes = Data("{\"actions\":".utf8)
    bytes.append(try canonical(actions(target: target)))
    bytes.append(contentsOf: ",\"bundle\":".utf8)
    bytes.append(bundle)
    bytes.append(contentsOf: ",\"policy\":".utf8)
    bytes.append(try canonical(policy))
    bytes.append(UInt8(ascii: "}"))
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  // JavaScript sorts keys by UTF-16 code units. Preserve UTF-8 string bytes and only
  // escape JSON syntax and ASCII controls as ECMAScript JSON.stringify does.
  private static func append(_ value: Any, to bytes: inout Data, depth: Int) throws {
    guard depth <= 32 else { throw WorkflowProcessingError.invalidResponse }
    if let entries = value as? [String: Any] {
      bytes.append(UInt8(ascii: "{"))
      for (index, key) in entries.keys.sorted(by: {
        $0.utf16.lexicographicallyPrecedes($1.utf16)
      }).enumerated() {
        if index > 0 { bytes.append(UInt8(ascii: ",")) }
        appendQuoted(key, to: &bytes)
        bytes.append(UInt8(ascii: ":"))
        guard let entry = entries[key] else { throw WorkflowProcessingError.invalidResponse }
        try append(entry, to: &bytes, depth: depth + 1)
      }
      bytes.append(UInt8(ascii: "}"))
    } else if let entries = value as? [Any] {
      bytes.append(UInt8(ascii: "["))
      for (index, entry) in entries.enumerated() {
        if index > 0 { bytes.append(UInt8(ascii: ",")) }
        try append(entry, to: &bytes, depth: depth + 1)
      }
      bytes.append(UInt8(ascii: "]"))
    } else if let string = value as? String {
      appendQuoted(string, to: &bytes)
    } else if let number = value as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        bytes.append(contentsOf: (number.boolValue ? "true" : "false").utf8)
      } else {
        let value = number.doubleValue
        guard value.isFinite, abs(value) <= 9_007_199_254_740_991,
          value == value.rounded(.towardZero)
        else { throw WorkflowProcessingError.invalidResponse }
        bytes.append(contentsOf: String(Int64(value)).utf8)
      }
    } else if value is NSNull {
      bytes.append(contentsOf: "null".utf8)
    } else {
      throw WorkflowProcessingError.invalidResponse
    }
  }

  private static func appendQuoted(_ value: String, to bytes: inout Data) {
    bytes.append(UInt8(ascii: "\""))
    for byte in value.utf8 {
      switch byte {
      case 8: bytes.append(contentsOf: "\\b".utf8)
      case 9: bytes.append(contentsOf: "\\t".utf8)
      case 10: bytes.append(contentsOf: "\\n".utf8)
      case 12: bytes.append(contentsOf: "\\f".utf8)
      case 13: bytes.append(contentsOf: "\\r".utf8)
      case 34: bytes.append(contentsOf: "\\\"".utf8)
      case 92: bytes.append(contentsOf: "\\\\".utf8)
      case 0..<32: bytes.append(contentsOf: String(format: "\\u%04x", Int(byte)).utf8)
      default: bytes.append(byte)
      }
    }
    bytes.append(UInt8(ascii: "\""))
  }
}
