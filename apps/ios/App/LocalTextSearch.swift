import Foundation
import RaiunCore

/// Incremental strict UTF-8 matching for an already admitted ordinary download.
struct LocalTextSearch {
  static let maximumSourceBytes: Int64 = 32 * 1_024 * 1_024
  private static let utf8BOM: [UInt8] = [0xef, 0xbb, 0xbf]
  private let query: String
  private var pendingUTF8 = Data()
  private var tail = ""
  private var atStart = true
  private var matched = false

  init(query: String) {
    self.query = query
  }

  mutating func consume(_ chunk: Data) throws {
    let bytes = pendingUTF8.isEmpty ? chunk : pendingUTF8 + chunk
    let end = Self.completePrefixEnd(bytes)
    pendingUTF8 = Data(bytes[end...])
    let body = bytes[..<end]
    guard !body.isEmpty else { return }
    let textBytes = atStart && body.starts(with: Self.utf8BOM) ? body.dropFirst(3) : body
    atStart = false
    guard textBytes.allSatisfy({ $0 >= 32 && $0 != 127 || $0 == 9 || $0 == 10 || $0 == 13 })
    else { throw TextEditorError.binaryContent }
    guard let text = String(validating: textBytes, as: UTF8.self)
    else { throw TextEditorError.malformedUTF8 }
    // Continue validating after a match, including any malformed final chunk.
    guard !matched else { return }
    let window = tail + text
    if let match = window.range(of: query, options: .caseInsensitive),
      match.upperBound < window.endIndex
    {
      matched = true
    } else {
      // Leave room for case folding, Unicode decomposition and a combining
      // sequence that starts at the end of the current chunk.
      tail = String(window.unicodeScalars.suffix(query.utf8.count * 4))
    }
  }

  func finish() throws -> Bool {
    guard pendingUTF8.isEmpty else { throw TextEditorError.malformedUTF8 }
    return matched || tail.range(of: query, options: .caseInsensitive) != nil
  }

  private static func completePrefixEnd(_ bytes: Data) -> Data.Index {
    guard let start = bytes.indices.suffix(4).reversed().first(where: { bytes[$0] & 0xc0 != 0x80 })
    else { return bytes.endIndex }
    let expected: Int
    switch bytes[start] {
    case 0xc2...0xdf: expected = 2
    case 0xe0...0xef: expected = 3
    case 0xf0...0xf4: expected = 4
    default: return bytes.endIndex
    }
    return bytes.distance(from: start, to: bytes.endIndex) < expected ? start : bytes.endIndex
  }
}
