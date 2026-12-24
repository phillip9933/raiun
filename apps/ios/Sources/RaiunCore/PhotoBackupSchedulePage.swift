import Foundation

/// A local ordering marker, not a Photos identifier or an access grant.
public struct PhotoBackupPageCursor: Codable, Comparable, Hashable, Sendable {
  fileprivate let digest: String

  public init(identifier: String) throws {
    digest = try PhotoBackupBaseline.digest(identifier)
  }

  public init(from decoder: any Decoder) throws {
    let value = try decoder.singleValueContainer().decode(String.self)
    guard value.utf8.count == 64,
      value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw PhotoBackupReviewError.invalidMetadata }
    digest = value
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(digest)
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.digest < rhs.digest }
}

public enum PhotoBackupSchedulePage {
  /// Includes assets excluded by the baseline. An incomplete index is refused.
  public static let maximumInventoryAssets = 20_000
  public static let maximumPageAssets = 8
  public static let maximumPageResources = 8

  public struct Row: Sendable {
    public let index: Int
    public let cursor: PhotoBackupPageCursor
  }

  public struct Asset: Sendable {
    public let cursor: PhotoBackupPageCursor
    public let metadata: PhotoBackupAsset?

    public init(cursor: PhotoBackupPageCursor, metadata: PhotoBackupAsset?) {
      self.cursor = cursor
      self.metadata = metadata
    }
  }

  /// Enumerate only identifiers at this stage. The caller opens asset metadata
  /// only for the returned rows and verifies the identifier again.
  public static func select(
    count: Int, after cursor: PhotoBackupPageCursor?, baseline: PhotoBackupBaseline?,
    identifierAt: (Int) throws -> String
  ) throws -> [Row] {
    try window(count: count, after: cursor, baseline: baseline, identifierAt: identifierAt).rows
  }

  public static func window(
    count: Int, after cursor: PhotoBackupPageCursor?, baseline: PhotoBackupBaseline?,
    identifierAt: (Int) throws -> String
  ) throws -> (rows: [Row], hasMore: Bool) {
    guard (0...maximumInventoryAssets).contains(count) else { throw PhotoBackupReviewError.limit }
    var identities = Set<PhotoBackupPageCursor>()
    var rows: [Row] = []
    for index in 0..<count {
      try Task.checkCancellation()
      let identity = try PhotoBackupPageCursor(identifier: identifierAt(index))
      guard identities.insert(identity).inserted else {
        throw PhotoBackupReviewError.invalidMetadata
      }
      if baseline?.containsDigest(identity.digest) == true { continue }
      rows.append(Row(index: index, cursor: identity))
    }
    rows.sort { $0.cursor < $1.cursor }
    let start = cursor.flatMap { marker in rows.firstIndex { $0.cursor > marker } } ?? 0
    return (
      Array(rows.dropFirst(start).prefix(maximumPageAssets)), start + maximumPageAssets < rows.count
    )
  }
}

/// A reviewed prefix. Moving past it never grants permission to transfer a later page.
public struct ScheduledPhotoBackupReview: Sendable {
  public let review: PhotoBackupReview
  public let first: PhotoBackupPageCursor?
  public let last: PhotoBackupPageCursor?
  public let needsReview: Bool
}
