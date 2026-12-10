import Foundation

/// Stable identifiers are independent of translated labels and visible positions.
enum CompactTabDestination: String, CaseIterable, Hashable {
  case files, offline, transfers, settings
}

enum CompactTabOrder {
  static let storageKey = "compactTabOrder"
  static let defaultValue = encode(CompactTabDestination.allCases)

  static func destinations(from stored: String) -> [CompactTabDestination] {
    normalize(
      stored.split(separator: ",").compactMap { CompactTabDestination(rawValue: String($0)) })
  }

  static func normalize(_ proposed: [CompactTabDestination]) -> [CompactTabDestination] {
    var result = [CompactTabDestination]()
    for destination in proposed + CompactTabDestination.allCases where !result.contains(destination)
    {
      result.append(destination)
    }
    return result
  }

  static func encode(_ destinations: [CompactTabDestination]) -> String {
    normalize(destinations).map(\.rawValue).joined(separator: ",")
  }

  static func moving(
    _ destination: CompactTabDestination, by offset: Int, in proposed: [CompactTabDestination]
  ) -> [CompactTabDestination] {
    var result = normalize(proposed)
    guard let index = result.firstIndex(of: destination),
      offset == -1 || offset == 1, result.indices.contains(index + offset)
    else { return result }
    result.swapAt(index, index + offset)
    return result
  }
}
