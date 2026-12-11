import Foundation
import RaiunCore

struct FavoriteSortKey: Sendable {
  let name: String
  let spaceID: Data
  let resourceID: Data
  let modifiedAt: Date?
  let createdAt: Date?
  let size: Int64?
  let type: String?

  init(
    name: String, spaceID: Data, resourceID: Data, modifiedAt: Date? = nil,
    createdAt: Date? = nil, size: Int64? = nil, contentType: String? = nil
  ) {
    self.name = name
    self.spaceID = spaceID
    self.resourceID = resourceID
    self.modifiedAt = modifiedAt
    self.createdAt = createdAt
    self.size = size
    let suffix = name.lastIndex(of: ".").map { name[name.index(after: $0)...] }
    type = suffix.flatMap { $0.isEmpty ? nil : String($0).lowercased() } ?? contentType
  }

  func precedes(_ other: Self, sort: BrowserFolderSort) -> Bool {
    let ascending = sort.ascending
    let primary: Bool?
    switch sort.criterion {
    case .name: primary = nil
    case .dateModified: primary = Self.order(modifiedAt, other.modifiedAt, ascending: ascending)
    case .dateCreated: primary = Self.order(createdAt, other.createdAt, ascending: ascending)
    case .size: primary = Self.order(size, other.size, ascending: ascending)
    case .fileType: primary = Self.order(type, other.type, ascending: ascending)
    }
    if let primary { return primary }
    let order = name.localizedStandardCompare(other.name)
    if order != .orderedSame {
      return ascending ? order == .orderedAscending : order == .orderedDescending
    }
    if spaceID != other.spaceID {
      return ascending
        ? spaceID.lexicographicallyPrecedes(other.spaceID)
        : other.spaceID.lexicographicallyPrecedes(spaceID)
    }
    if resourceID == other.resourceID { return false }
    return ascending
      ? resourceID.lexicographicallyPrecedes(other.resourceID)
      : other.resourceID.lexicographicallyPrecedes(resourceID)
  }

  private static func order<Value: Comparable>(
    _ lhs: Value?, _ rhs: Value?, ascending: Bool
  ) -> Bool? {
    switch (lhs, rhs) {
    case (nil, nil): nil
    case (nil, _): false
    case (_, nil): true
    case (let lhs?, let rhs?) where lhs != rhs: ascending ? lhs < rhs : lhs > rhs
    default: nil
    }
  }
}

struct FavoritesDisplayRequest: Equatable, Sendable {
  let listingID: UUID
  let query: String
  let showHidden: Bool
  let sort: BrowserFolderSort

  func displayedRows(_ rows: [FavoriteRow]) async throws -> [FavoriteRow] {
    try Task.checkCancellation()
    let worker = Task.detached(priority: .userInitiated) {
      let options = BrowserFileDisplay(showHidden: showHidden)
      let matching = try rows.filter { row in
        try Task.checkCancellation()
        return options.includes(name: row.title, matching: query)
      }
      return try matching.sorted {
        try Task.checkCancellation()
        return $0.sortKey.precedes($1.sortKey, sort: sort)
      }
    }
    return try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
  }
}
