import CryptoKit
import Foundation

/// Read-only comparison of the direct children of one ordinary folder pair.
/// Supply unfiltered inventories, including placeholders for skipped entries.
/// An incomplete inventory cannot prove even a single name is safe to create.
public enum FolderSyncReview {
  public static let maximumFileBytes = 16 * 1_024 * 1_024
  private static let serverCopyPrefix = "Raiun server copy-"
  private static let foldedServerCopyPrefix = foldedName(serverCopyPrefix)
  private static let recoveryPrefix = "Raiun device recovery-"
  private static let foldedRecoveryPrefix = foldedName(recoveryPrefix)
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

  static func validLocalEditName(_ name: String) -> Bool {
    validCopyName(name) && !foldedName(name).hasPrefix(foldedServerCopyPrefix)
      && !isRecoveryCopy(name)
  }

  static func isRecoveryCopy(_ name: String) -> Bool {
    foldedName(name).hasPrefix(foldedRecoveryPrefix)
  }

  /// The generated name stays private until the conditional PUT. The extension
  /// is carried over only when it is a short, ordinary ASCII suffix.
  public static func cloudRecoveryName(for original: String) throws -> String {
    guard validLocalEditName(original) else { throw CloudError.invalidName }
    let ext = (original as NSString).pathExtension
    let suffix = validRecoveryExtension(ext) ? ".\(ext)" : ""
    return recoveryPrefix + UUID().uuidString.lowercased() + suffix
  }

  private static func validRecoveryExtension(_ value: String) -> Bool {
    (1...10).contains(value.utf8.count)
      && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
      }
  }

  static func validateCloudRecoveryDestination(_ name: String) throws {
    let parts = name.dropFirst(recoveryPrefix.count).split(
      separator: ".", omittingEmptySubsequences: false)
    guard name.utf8.starts(with: recoveryPrefix.utf8), (1...2).contains(parts.count),
      let raw = parts.first, let nonce = UUID(uuidString: String(raw)),
      raw.utf8.elementsEqual(nonce.uuidString.lowercased().utf8),
      parts.count == 1 || validRecoveryExtension(String(parts[1]))
    else { throw CloudError.invalidName }
  }

  public typealias Decision = FolderSyncDecision

  public struct Entry<Value: Sendable>: Sendable {
    public let name: String
    public let value: Value
    /// The reviewed original versions, when the user may check their bytes for equality.
    public let match: Decision.Baseline?

    public init(name: String, value: Value) {
      self.init(name: name, value: value, match: nil)
    }

    fileprivate init(name: String, value: Value, match: Decision.Baseline?) {
      self.name = name
      self.value = value
      self.match = match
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
    let pendingEdit: Bool

    public init(baseline: Decision.Baseline?, pendingDownload: Bool, pendingEdit: Bool = false) {
      self.pendingEdit = pendingEdit
      self.baseline = baseline
      self.pendingDownload = pendingDownload
    }
  }

  public enum Failure: Error { case incomplete, tooLarge, invalidEntry }

  public static func compare(
    local: Inventory<Decision.Local>, remote: Inventory<Decision.Remote>,
    history: [Entry<History>], offerServerCopies: Bool = false,
    serverCopies: [Entry<Decision.Baseline>] = [], offerCloudRestore: Bool = false,
    offerLocalEdits: Bool = false, reservedFolders: [String] = [], offerMissingFolders: Bool = false
  ) throws -> [Entry<Decision>] {
    try Task.checkCancellation()
    try local.validate()
    try remote.validate()
    var index = Names()
    let phone = try index.add(local.entries)
    let server = try index.add(remote.entries)
    let prior = try index.add(history)
    // Sibling receipts can prove a matching version, never absence or a restore.
    let copies = try index.add(serverCopies)
    let reserved = Set(reservedFolders.map(foldedName))
    let children = Set(reservedFolders.map { Data($0.utf8) })
    var rows: [Entry<Decision>] = []
    for key in index.names.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      try Task.checkCancellation()
      guard let name = index.names[key] else { continue }
      if name.artifact { continue }
      let decision: Decision
      var match: Decision.Baseline? = nil
      if index.collisions.contains(name.folded) || name.folded.hasSuffix(".vault") {
        decision = .conflict(.occupied)
      } else if case .nonFile? = phone[key], case .nonFile? = server[key],
        prior[key] == nil, copies[key] == nil, validLocalEditName(name.original),
        !index.equivalents.contains(foldedName(".\(name.original).icloud")),
        !reserved.contains(name.folded) || children.contains(key)
      {
        decision = .matchingFolder
      } else if reserved.contains(name.folded) {
        // Never treat a disappeared or replaced subtree as a new ordinary file.
        decision = .conflict(.occupied)
      } else if offerMissingFolders, prior[key] == nil, copies[key] == nil,
        validLocalEditName(name.original),
        !index.equivalents.contains(foldedName(".\(name.original).icloud")),
        case .nonFile? = phone[key], server[key] == nil
      {
        decision = .missingInCloud
      } else if offerMissingFolders, prior[key] == nil, copies[key] == nil,
        validLocalEditName(name.original),
        !index.equivalents.contains(foldedName(".\(name.original).icloud")),
        case .nonFile? = server[key], phone[key] == nil
      {
        decision = .missingOnDevice
      } else if copies[key] != nil, phone[key] == nil || server[key] == nil {
        decision = .conflict(.previousCopyMissing)
      } else if let saved = copies[key], case .file(let current)? = server[key],
        !saved.remote.resourceID.utf8.elementsEqual(current.resourceID.utf8)
      {
        decision = .conflict(.remoteIdentityChanged)
      } else if offerCloudRestore, server[key] == nil, case .file(let local)? = phone[key],
        let history = prior[key], !history.pendingDownload, let baseline = history.baseline,
        baseline.local == local
      {
        decision = .offerCloudRestore(.init(local: local, remote: baseline.remote))
      } else if phone[key] == nil, case .file(let remote)? = server[key],
        let history = prior[key], !history.pendingDownload, let baseline = history.baseline,
        baseline.remote == remote
      {
        decision = .offerDeviceRestore(.init(local: baseline.local, remote: remote))
      } else {
        let compared = Decision.compare(
          baseline: prior[key]?.baseline, local: phone[key] ?? .missing,
          remote: server[key] ?? .missing, pendingDownload: prior[key]?.pendingDownload ?? false)
        if offerServerCopies, hasUnreconciledOriginals(compared), validLocalEditName(name.original),
          !index.equivalents.contains(foldedName(".\(name.original).icloud")),
          case .file(let local)? = phone[key], case .file(let remote)? = server[key]
        {
          match = .init(local: local, remote: remote)
        }
        // A non-create upload suggestion requires a changed local hash, an exact remote
        // baseline match and no pending download. Sibling history cannot authorize replacement.
        if compared == .unchanged, prior[key]?.pendingEdit == true,
          case .file(let local)? = phone[key], case .file(let remote)? = server[key]
        {
          // The user may have reverted the local edit during an interrupted PUT.
          // Offer an explicit byte comparison to resolve the uncertain receipt.
          match = .init(local: local, remote: remote)
          decision = .awaitingVerification
        } else if offerLocalEdits, case .suggestUpload(let edited, let server?) = compared,
          let baseline = prior[key]?.baseline, copies[key] == nil,
          validLocalEditName(name.original),
          !index.equivalents.contains(foldedName(".\(name.original).icloud"))
        {
          // Receipts retain the verified hash, ID and ETag. Carry the length
          // from this exact matching listing into the edit budget and GET.
          decision = .offerLocalEdit(
            local: edited, previous: .init(local: baseline.local, remote: server))
        } else if offerServerCopies, hasUnreconciledOriginals(compared),
          case .file(let local)? = phone[key], case .file(let remote)? = server[key],
          let destinationName = serverCopyName(for: name.original, remote: remote)
        {
          let saved = copies[key]
          let folded = foldedName(destinationName)
          let placeholder = index.equivalents.contains(foldedName(".\(destinationName).icloud"))
          if saved?.remote == remote, saved?.local == local {
            // The user reconciled the originals. Do not change history during review.
            decision = .unchanged
          } else if !index.equivalents.contains(folded), !placeholder {
            decision = .offerServerCopy(
              .init(
                local: local, remote: remote, destinationName: destinationName,
                previousDownload: saved?.remote == remote ? saved?.local : nil))
          } else if !placeholder, !index.collisions.contains(folded), saved?.remote == remote,
            case .file(let sibling)? = phone[Data(destinationName.utf8)], saved?.local == sibling
          {
            decision = .serverCopySaved
          } else {
            decision = compared
          }
        } else {
          decision = compared
        }
      }
      rows.append(Entry(name: name.original, value: decision, match: match))
    }
    return rows
  }

  private static func hasUnreconciledOriginals(_ decision: Decision) -> Bool {
    switch decision {
    case .conflict(.noCommonBaseline), .conflict(.bothEdited),
      .suggestDownload(_, preserving: .some):
      true
    default: false
    }
  }

  static func serverCopyName(for original: String, remote: Decision.Remote) -> String? {
    guard validCopyName(original) else { return nil }
    // Match the Android version suffix without exposing the resource identifier or ETag.
    var version = Data()
    for part in [remote.resourceID, remote.etag] {
      guard let length = UInt32(exactly: part.utf8.count) else { return nil }
      var count = length.bigEndian
      withUnsafeBytes(of: &count) { version.append(contentsOf: $0) }
      version.append(contentsOf: part.utf8)
    }
    let suffix = SHA256.hash(data: version).prefix(8).map { String(format: "%02x", $0) }.joined()
    var labelUnits = original.utf16.prefix(60)
    if let last = labelUnits.last, (0xD800...0xDBFF).contains(last) {
      labelUnits = labelUnits.dropLast()
    }
    let label = String(decoding: labelUnits, as: UTF16.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var destination = "\(serverCopyPrefix)\(suffix)-\(label)"
    if let dot = original.lastIndex(of: ".") {
      let ext = original[original.index(after: dot)...]
      if (1...10).contains(ext.utf8.count),
        ext.utf8.allSatisfy({
          (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }), !label.hasSuffix(".\(ext)")
      {
        destination += ".\(ext)"
      }
    }
    return validCopyName(destination) ? destination : nil
  }

  private struct Name {
    let original: String
    let folded: String
    var artifact: Bool {
      folded.hasPrefix(FolderSyncReview.foldedServerCopyPrefix)
        || folded.hasPrefix(FolderSyncReview.foldedRecoveryPrefix) || folded.hasPrefix(".trashed-")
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
