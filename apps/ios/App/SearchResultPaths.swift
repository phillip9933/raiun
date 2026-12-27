import Foundation

enum SearchResultPaths {
  struct Location {
    let name: String
    let space: String?
    let parent: [String]
  }

  static func relativeParent(of file: URL, root: URL) -> [String]? {
    let parent = file.deletingLastPathComponent().pathComponents
    let rootParts = root.pathComponents
    guard parent.count >= rootParts.count,
      zip(parent, rootParts).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) })
    else { return nil }
    return Array(parent.dropFirst(rootParts.count))
  }

  /// Results already show the Space, so compare parent suffixes only among
  /// rows whose displayed name and Space would otherwise look alike.
  static func distinguishingParents(_ locations: [Location]) -> [String?] {
    locations.enumerated().map { index, location in
      let others = locations.enumerated().filter {
        $0.offset != index
          && equivalent($0.element.name, location.name)
          && equivalent($0.element.space ?? "", location.space ?? "")
      }.map(\.element.parent)
      guard !others.isEmpty else { return nil }
      guard !location.parent.isEmpty else { return location.space }
      for depth in 1...location.parent.count {
        let suffix = location.parent.suffix(depth).joined(separator: " / ")
        if !others.contains(where: { other in
          equivalent(other.suffix(depth).joined(separator: " / "), suffix)
        }) {
          return suffix
        }
      }
      return location.parent.joined(separator: " / ")
    }
  }

  private static func equivalent(_ left: String, _ right: String) -> Bool {
    left.compare(right, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
  }
}
