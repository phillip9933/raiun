import Foundation

/// Presentation order for a folder listing.
public struct BrowserFolderSort: Equatable, Sendable {
  public enum Criterion: String, CaseIterable, Hashable, Sendable {
    case name, dateModified, dateCreated, size, fileType
  }

  /// Optional DAV properties for the selected listing.
  public struct Metadata: Equatable, Sendable {
    public let createdAt: Date?
    public let mimeType: String?

    public init(createdAt: Date? = nil, mimeType: String? = nil) {
      self.createdAt = createdAt
      self.mimeType = mimeType
    }
  }

  public var criterion: Criterion
  public var ascending: Bool

  public init(criterion: Criterion = .name, ascending: Bool = true) {
    self.criterion = criterion
    self.ascending = ascending
  }

  public func sorted(
    _ items: [CloudItem], metadata: (CloudItem) -> Metadata = { _ in Metadata() }
  ) -> [CloudItem] {
    // Snapshot metadata once per item; comparisons must observe one consistent value.
    let entries = items.map { Entry(item: $0, metadata: metadata($0)) }
    return entries.sorted { left, right in
      let lhs = left.item
      let rhs = right.item
      if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
      let primary: ComparisonResult
      switch criterion {
      case .name: primary = Self.compareNames(lhs.name, rhs.name)
      case .dateModified:
        primary = Self.compare(
          lhs.modifiedAt?.timeIntervalSince1970 ?? 0,
          rhs.modifiedAt?.timeIntervalSince1970 ?? 0)
      case .dateCreated:
        primary = Self.compare(
          left.metadata.createdAt?.timeIntervalSince1970 ?? 0,
          right.metadata.createdAt?.timeIntervalSince1970 ?? 0)
      case .size: primary = Self.compare(lhs.size ?? 0, rhs.size ?? 0)
      case .fileType: primary = Self.compareNames(left.fileType, right.fileType)
      }
      let order = primary == .orderedSame ? Self.compareNames(lhs.name, rhs.name) : primary
      if order != .orderedSame {
        return ascending ? order == .orderedAscending : order == .orderedDescending
      }
      // Identity ties stay stable across direction changes and input refreshes.
      if lhs.id != rhs.id { return lhs.id < rhs.id }
      if lhs.url != rhs.url { return lhs.url.absoluteString < rhs.url.absoluteString }
      return lhs.name < rhs.name
    }.map(\.item)
  }

  private struct Entry {
    let item: CloudItem
    let metadata: Metadata

    var fileType: String {
      let suffix =
        item.name.lastIndex(of: ".").map { String(item.name[item.name.index(after: $0)...]) } ?? ""
      return suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? metadata.mimeType ?? "" : suffix
    }
  }

  private static func compareNames(_ lhs: String, _ rhs: String) -> ComparisonResult {
    lhs.compare(rhs, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }

  private static func compare<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
    lhs == rhs ? .orderedSame : lhs < rhs ? .orderedAscending : .orderedDescending
  }
}
