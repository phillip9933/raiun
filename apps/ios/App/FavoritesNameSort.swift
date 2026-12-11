import Foundation

struct FavoriteNameSortKey: Equatable {
  let name: String
  let spaceID: Data
  let resourceID: Data

  func precedes(_ other: Self, ascending: Bool) -> Bool {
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
}

enum FavoriteNameSort {
  static func ordered<Value>(
    _ values: [Value], ascending: Bool, key: (Value) -> FavoriteNameSortKey
  ) -> [Value] {
    values.sorted { key($0).precedes(key($1), ascending: ascending) }
  }
}
