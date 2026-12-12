import CryptoKit
import Foundation
import Observation
import RaiunCore

struct BrowserFolderPreferenceScope: Equatable {
  fileprivate let digest: String

  init?(accountID: String, space: CloudSpace, folderID: String) {
    guard !accountID.isEmpty, !space.id.isEmpty, !folderID.isEmpty,
      space.isPersonal == true || space.isProject == true
    else { return nil }
    // The local account ID is generated for each new sign-in and survives reauthorization.
    // Use opaque item IDs so a folder rename retains its preferences.
    var bytes = Data()
    for value in [accountID, space.id, folderID] {
      var count = UInt64(value.utf8.count).bigEndian
      withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
      bytes.append(contentsOf: value.utf8)
    }
    digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
}

struct BrowserFolderDisplayOverrides: Equatable {
  var layout: BrowserFileLayout?
  var sort: BrowserFolderSort?

  var isEmpty: Bool { layout == nil && sort == nil }
}

@MainActor
@Observable
final class BrowserFolderPreferences {
  static let storageKey = "browserFolderPreferences.v1"
  static let shared: BrowserFolderPreferences = {
    #if DEBUG
      // DEV-LIMIT(IOS-001): Synthetic browser journeys start with no saved folder preferences.
      if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
        return BrowserFolderPreferences(defaults: nil)
      }
    #endif
    return BrowserFolderPreferences(defaults: .standard)
  }()

  private static let capacity = 256
  private let defaults: UserDefaults?
  private var entries: [Entry]

  init(defaults: UserDefaults?) {
    self.defaults = defaults
    let records = defaults?.array(forKey: Self.storageKey) as? [[String: String]] ?? []
    var seen = Set<String>()
    entries = records.prefix(Self.capacity).compactMap { record in
      guard let entry = Entry(record: record), seen.insert(entry.digest).inserted else {
        return nil
      }
      return entry
    }
  }

  func overrides(for scope: BrowserFolderPreferenceScope?) -> BrowserFolderDisplayOverrides {
    guard let scope else { return BrowserFolderDisplayOverrides() }
    return entries.first(where: { $0.digest == scope.digest })?.overrides
      ?? BrowserFolderDisplayOverrides()
  }

  func set(_ overrides: BrowserFolderDisplayOverrides, for scope: BrowserFolderPreferenceScope) {
    var updated = entries.filter { $0.digest != scope.digest }
    if !overrides.isEmpty {
      updated.insert(Entry(digest: scope.digest, overrides: overrides), at: 0)
      if updated.count > Self.capacity { updated.removeLast() }
    }
    if updated.isEmpty {
      defaults?.removeObject(forKey: Self.storageKey)
    } else {
      defaults?.set(updated.map(\.record), forKey: Self.storageKey)
    }
    entries = updated
  }

  private struct Entry {
    let digest: String
    let overrides: BrowserFolderDisplayOverrides

    init(digest: String, overrides: BrowserFolderDisplayOverrides) {
      self.digest = digest
      self.overrides = overrides
    }

    init?(record: [String: String]) {
      guard let digest = record["key"], digest.utf8.count == 64,
        digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { return nil }
      let layout = record["layout"].flatMap(BrowserFileLayout.init(rawValue:))
      let sort = record["sort"].flatMap(BrowserFolderSort.Criterion.init(rawValue:)).flatMap {
        criterion -> BrowserFolderSort? in
        guard let direction = record["ascending"].flatMap(Bool.init) else { return nil }
        return BrowserFolderSort(criterion: criterion, ascending: direction)
      }
      let overrides = BrowserFolderDisplayOverrides(layout: layout, sort: sort)
      guard !overrides.isEmpty else { return nil }
      self.init(digest: digest, overrides: overrides)
    }

    var record: [String: String] {
      var values = ["key": digest]
      if let layout = overrides.layout { values["layout"] = layout.rawValue }
      if let sort = overrides.sort {
        values["sort"] = sort.criterion.rawValue
        values["ascending"] = String(sort.ascending)
      }
      return values
    }
  }
}
