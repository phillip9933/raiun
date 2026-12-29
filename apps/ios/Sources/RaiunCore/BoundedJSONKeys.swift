import Foundation

enum BoundedJSONKeys {
  enum Failure: Error { case invalid }

  /// Foundation can coalesce repeated names when it creates a dictionary.
  /// Check the original keys and capacity before parsing the JSON value.
  static func validate(_ bytes: Data, maximumDepth: Int, maximumContainers: Int) throws {
    try bytes.withUnsafeBytes {
      try scan(
        $0.bindMemory(to: UInt8.self), maximumDepth: maximumDepth,
        maximumContainers: maximumContainers)
    }
  }

  private static func scan(
    _ bytes: UnsafeBufferPointer<UInt8>, maximumDepth: Int, maximumContainers: Int
  ) throws {
    var objects: [Set<String>?] = []
    var containerCount = 0
    var cursor = 0
    while cursor < bytes.count {
      switch bytes[cursor] {
      case 123, 91:
        containerCount += 1
        guard objects.count < maximumDepth, containerCount <= maximumContainers
        else { throw Failure.invalid }
        objects.append(bytes[cursor] == 123 ? [] : nil)
      case 125, 93:
        guard !objects.isEmpty else { throw Failure.invalid }
        objects.removeLast()
      case 34:
        let start = cursor
        let (end, escaped) = try stringEnd(bytes, start: start)
        cursor = end
        var next = end + 1
        while next < bytes.count, [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
        if next < bytes.count, bytes[next] == 58 {
          guard !objects.isEmpty else { throw Failure.invalid }
          let name: String
          if escaped {
            name = try JSONDecoder().decode(String.self, from: Data(bytes[start...end]))
          } else {
            name = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
          }
          guard objects[objects.count - 1]?.insert(name).inserted == true else {
            throw Failure.invalid
          }
        }
      default: break
      }
      cursor += 1
    }
    guard objects.isEmpty else { throw Failure.invalid }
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
    throw Failure.invalid
  }
}
