import Foundation

/// Stable identifiers are independent of translated labels and visible positions.
enum CompactTabDestination: String, CaseIterable, Hashable {
  case recents, favorites, personal, shares, spaces, offline, transfers
}

enum CompactTabOrder {
  static let storageKey = "compactPinnedNavigation"
  static let legacyStorageKey = "compactTabOrder"
  static let minCount = 3
  static let maxCount = 5
  static let defaults: [CompactTabDestination] = [
    .recents, .favorites, .personal, .shares, .spaces,
  ]
  static let defaultValue = encode(defaults)

  static func destinations(from stored: String, legacy: String = "") -> [CompactTabDestination] {
    if !stored.isEmpty {
      let pins = parse(stored)
      // A previous three-item dock could include Home. Keep the other two in order.
      if stored.split(separator: ",").contains("home"), Set(pins).count == minCount - 1,
        let replacement = [CompactTabDestination.personal, .recents, .favorites].first(where: {
          !pins.contains($0)
        })
      {
        return normalize(pins + [replacement])
      }
      return normalize(pins)
    }
    // The former untouched four-tab layout is not a user customization.
    guard !legacy.isEmpty, legacy != "files,offline,transfers,settings" else { return defaults }
    let migrated = legacy.split(separator: ",").compactMap { value -> CompactTabDestination? in
      if value == "files" { return .personal }
      return CompactTabDestination(rawValue: String(value))
    }
    return normalize(migrated)
  }

  static func normalize(_ proposed: [CompactTabDestination]) -> [CompactTabDestination] {
    var result = [CompactTabDestination]()
    for destination in proposed where !result.contains(destination) {
      result.append(destination)
      if result.count == maxCount { break }
    }
    return result.count >= minCount ? result : defaults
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

  static func toggling(
    _ destination: CompactTabDestination, in proposed: [CompactTabDestination]
  ) -> [CompactTabDestination] {
    var result = normalize(proposed)
    if let index = result.firstIndex(of: destination) {
      if result.count > minCount { result.remove(at: index) }
    } else if result.count < maxCount {
      result.append(destination)
    }
    return result
  }

  private static func parse(_ stored: String) -> [CompactTabDestination] {
    stored.split(separator: ",").compactMap { CompactTabDestination(rawValue: String($0)) }
  }
}
