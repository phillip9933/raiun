import Foundation

/// Read-only comparison of the direct children of one ordinary folder pair.
/// Supply unfiltered inventories, including placeholders for skipped entries.
/// An incomplete inventory cannot prove even a single name is safe to create.
public enum FolderSyncReview {
  public static let maximumFileBytes = 16 * 1_024 * 1_024
  static func foldedName(_ name: String) -> String {
    name.precomposedStringWithCompatibilityMapping.folding(
      options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
  }
  static func validCopyName(_ name: String) -> Bool {
    let canonical = FolderSyncReview.foldedName(name)
    return [name, canonical].allSatisfy {
      $0.utf8.count <= 255 && !$0.hasPrefix(".") && !$0.lowercased().hasSuffix(".icloud")
        && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
        && (try? EndpointPolicy.validateName($0)) != nil
    }
  }

  public typealias Decision = FolderSyncDecision

  public struct Entry<Value: Sendable>: Sendable {
    public let name: String
    public let value: Value

    public init(name: String, value: Value) {
      self.name = name
      self.value = value
    }
  }

  public struct Inventory<Version: Sendable>: Sendable {
    public let entries: [Entry<Decision.Observation<Version>>]
    public let complete: Bool

    public init(entries: [Entry<Decision.Observation<Version>>], complete: Bool) {
      self.entries = entries
      self.complete = complete
    }

    func validate() throws {
      guard complete else { throw Failure.incomplete }
      guard entries.count <= 10_000 else { throw Failure.tooLarge }
      for entry in entries {
        if case .missing = entry.value { throw Failure.invalidEntry }
      }
    }
  }

  public struct History: Sendable {
    public let baseline: Decision.Baseline?
    public let pendingDownload: Bool

    public init(baseline: Decision.Baseline?, pendingDownload: Bool) {
      self.baseline = baseline
      self.pendingDownload = pendingDownload
    }
  }

  public enum Failure: Error { case incomplete, tooLarge, invalidEntry }

  public static func compare(
    local: Inventory<Decision.Local>, remote: Inventory<Decision.Remote>,
    history: [Entry<History>]
  ) throws -> [Entry<Decision>] {
    try Task.checkCancellation()
    try local.validate()
    try remote.validate()
    var index = Names()
    let phone = try index.add(local.entries)
    let server = try index.add(remote.entries)
    let prior = try index.add(history)
    var rows: [Entry<Decision>] = []
    for key in index.names.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      try Task.checkCancellation()
      guard let name = index.names[key] else { continue }
      if name.artifact { continue }
      let decision: Decision
      if index.collisions.contains(name.folded) || name.folded.hasSuffix(".vault") {
        decision = .conflict(.occupied)
      } else if phone[key] == nil, case .file(let remote)? = server[key],
        let history = prior[key], !history.pendingDownload, let baseline = history.baseline,
        baseline.remote == remote
      {
        decision = .offerDeviceRestore(baseline)
      } else {
        decision = Decision.compare(
          baseline: prior[key]?.baseline, local: phone[key] ?? .missing,
          remote: server[key] ?? .missing, pendingDownload: prior[key]?.pendingDownload ?? false)
      }
      rows.append(Entry(name: name.original, value: decision))
    }
    return rows
  }

  private struct Name {
    let original: String
    let folded: String
    var artifact: Bool {
      folded.hasPrefix("raiun server copy-") || folded.hasPrefix(".trashed-")
        || folded.hasPrefix(".pending-")
    }
  }

  private struct Names {
    // Swift String keys can hide canonically equivalent, byte-distinct names.
    var names: [Data: Name] = [:]
    var equivalents = Set<String>()
    var collisions = Set<String>()

    mutating func add<Value>(_ entries: [Entry<Value>]) throws -> [Data: Value] {
      guard entries.count <= 10_000 else { throw Failure.tooLarge }
      var values: [Data: Value] = [:]
      for entry in entries {
        try Task.checkCancellation()
        let raw = entry.name
        guard raw.utf8.count <= 255 else { throw Failure.invalidEntry }
        let key = Data(raw.utf8)
        guard values.updateValue(entry.value, forKey: key) == nil else {
          throw Failure.invalidEntry
        }
        if names[key] != nil { continue }
        guard names.count < 10_000 else { throw Failure.tooLarge }
        let folded = FolderSyncReview.foldedName(raw)
        for spelling in [raw, folded] {
          guard spelling == spelling.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw Failure.invalidEntry
          }
          do { try EndpointPolicy.validateName(spelling) } catch CloudError.vaultUnsupported {
            // Display the boundary as occupied. Never offer to copy or enter it.
          } catch CloudError.invalidName {
            // Skipping a possible alias could make its counterpart look absent.
            throw Failure.invalidEntry
          }
        }
        if !equivalents.insert(folded).inserted { collisions.insert(folded) }
        names[key] = Name(original: raw, folded: folded)
      }
      return values
    }
  }
}
