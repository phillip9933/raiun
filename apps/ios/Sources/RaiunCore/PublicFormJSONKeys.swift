import Foundation

enum PublicFormJSONKeys {
  /// Run after JSON capacity checks. Foundation can coalesce repeated names when it
  /// creates a dictionary, so use the original keys to reject ambiguous form or receipt data.
  static func validate(_ bytes: Data) throws {
    try bytes.withUnsafeBytes { try scan($0.bindMemory(to: UInt8.self)) }
  }

  private static func scan(_ bytes: UnsafeBufferPointer<UInt8>) throws {
    var objects: [Set<String>?] = []
    var cursor = 0
    while cursor < bytes.count {
      switch bytes[cursor] {
      case 123: objects.append([])
      case 91: objects.append(nil)
      case 125, 93:
        guard !objects.isEmpty else { throw PublicFormsError.invalidForm }
        objects.removeLast()
      case 34:
        let start = cursor
        let (end, escaped) = try stringEnd(bytes, start: start)
        cursor = end
        var next = end + 1
        while next < bytes.count, [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
        if next < bytes.count, bytes[next] == 58 {
          guard !objects.isEmpty else { throw PublicFormsError.invalidForm }
          let name: String
          if escaped {
            name = try JSONDecoder().decode(String.self, from: Data(bytes[start...end]))
          } else {
            name = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
          }
          guard objects[objects.count - 1]?.insert(name).inserted == true else {
            throw PublicFormsError.invalidForm
          }
        }
      default: break
      }
      cursor += 1
    }
    guard objects.isEmpty else { throw PublicFormsError.invalidForm }
  }

  private static func stringEnd(
    _ bytes: UnsafeBufferPointer<UInt8>, start: Int
  ) throws -> (end: Int, escaped: Bool) {
    var cursor = start + 1
    var escaped = false
    while cursor < bytes.count {
      switch bytes[cursor] {
      case 34: return (cursor, escaped)
      case 92:
        escaped = true
        cursor += 2
      default: cursor += 1
      }
    }
    throw PublicFormsError.invalidForm
  }
}
