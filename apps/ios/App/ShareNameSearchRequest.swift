import Foundation

/// A display name seeds a user-chosen search, never a resource URL or a share-source identity.
struct ShareNameSearchRequest: Identifiable {
  let id = UUID()
  let rowID: UUID
  let inventoryAttempt: UUID
  let pattern: String

  init?(rowID: UUID, inventoryAttempt: UUID, path: String?) {
    guard let pattern = Self.pattern(from: path) else { return nil }
    self.rowID = rowID
    self.inventoryAttempt = inventoryAttempt
    self.pattern = pattern
  }

  func matches(rowID: UUID, inventoryAttempt: UUID, path: String?) -> Bool {
    guard self.rowID == rowID, self.inventoryAttempt == inventoryAttempt,
      let candidate = Self.pattern(from: path)
    else { return false }
    return pattern.utf8.elementsEqual(candidate.utf8)
  }

  static func pattern(from path: String?) -> String? {
    guard let path, path.utf8.count <= 4_096, !path.contains("://"),
      !path.contains("\\"),
      !path.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || $0.value == 0xFFFE || $0.value == 0xFFFF
      })
    else { return nil }
    let name = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let name, !name.isEmpty, name != ".", name != ".." else { return nil }
    return name
  }
}
