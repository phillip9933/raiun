import CryptoKit
import Foundation

/// Selects consented copies from a complete comparison of one folder pair.
/// The caller must exclude interrupted downloads and revalidate before each copy.
public struct FolderSyncAutomaticPlan: Sendable {
  public struct Action: Sendable {
    public let path: FolderSyncPath
    public let row: FolderSyncPreview.Row
  }
  public let actions: [Action]
  /// Resolve every candidate before creating any folder. File transfers take
  /// priority in a separate pass and contents wait for a new comparison.
  public let deviceFolders: [Action]
  public static let maximumActions = 32
  public var selected: [FolderSyncPreview.Row] { actions.map(\.row) }
  public let needsReview: Bool
  /// Eligible files that did not fit in this batch.
  public let hasMore: Bool

  /// Only opaque fingerprints survive between foreground passes. Restarting
  /// the process or changing consent requires two fresh observations.
  public struct EditSamples: Sendable {
    fileprivate let observedAt: ContinuousClock.Instant
    fileprivate let fingerprints: Set<Data>
  }
  private let pairID: UUID?
  private let editConsent: UUID?
  public let editSamples: EditSamples?
  public let waitingForStableEdit: Bool

  private typealias Folder = (path: FolderSyncPath, rows: [FolderSyncPreview.Row])

  private static let maximumBatchBytes: Int64 = 128 * 1_024 * 1_024

  public init(rows: [FolderSyncPreview.Row]) throws {
    try self.init(
      folders: [(.init(), rows)], pair: nil, previous: nil, now: .now)
  }

  /// Current deployments support conditional edits to a verified version.
  /// New cloud names still require the user's separate create decision.
  public init(
    rows: [FolderSyncPreview.Row], pair: FolderSyncPair, previous: EditSamples?,
    now: ContinuousClock.Instant = .now
  ) throws {
    try self.init(
      folders: [(.init(), rows)], pair: pair, previous: previous, now: now)
  }

  @MainActor
  public init(
    tree: [FolderSyncPreview], pair: FolderSyncPair, previous: EditSamples?,
    now: ContinuousClock.Instant = .now
  ) throws {
    guard let root = tree.first, root.path.steps.isEmpty,
      tree.allSatisfy({ $0.pairID == pair.id && $0.revision == root.revision && .now < $0.expires })
    else { throw FolderSyncPreview.Failure.stale }
    try self.init(
      folders: tree.map { ($0.path, $0.rows) }, pair: pair, previous: previous,
      now: now)
  }

  private init(
    folders: [Folder], pair: FolderSyncPair?,
    previous: EditSamples?, now: ContinuousClock.Instant
  ) throws {
    if let pair {
      guard pair.automaticDownloads == true, !pair.hasPendingDeviceFolder,
        folders.count == 1 || pair.includesMatchingSubfolders
      else {
        throw FolderSyncPreview.Failure.stale
      }
    }
    let consent = pair?.editConsent
    let prior = previous.flatMap { sample -> Set<Data>? in
      let age = sample.observedAt.duration(to: now)
      return age >= .seconds(60) && age <= .seconds(86_400) ? sample.fingerprints : nil
    }
    var observations = Set<Data>()
    var waiting = false
    guard folders.reduce(0, { $0 + $1.rows.count }) <= 10_000 else {
      throw FolderSyncReview.Failure.tooLarge
    }
    var resourceIDs = Set<Data>()
    var copies: [Action] = []
    var missing: [Action] = []
    var bytesUsed: Int64 = 0
    var needsReview = false
    var hasMore = false

    for folder in folders {
      let originals = try pair?.eligibleCloudEdits(in: folder.path) ?? [:]
      var names = Set<String>()
      for row in folder.rows {
        try Task.checkCancellation()
        guard names.insert(try Self.nameKey(row.name)).inserted else {
          throw FolderSyncReview.Failure.invalidEntry
        }
        guard FolderSyncReview.validLocalEditName(row.name) else {
          if row.value != .unchanged && row.value != .matchingFolder { needsReview = true }
          continue
        }
        let size: Int64?
        switch row.value {
        case .unchanged, .matchingFolder:
          continue
        case .missingOnDevice where pair?.createsDeviceFolders == true && row.match == nil:
          guard missing.count + folders.count <= 256 else {
            throw FolderSyncReview.Failure.tooLarge
          }
          missing.append(.init(path: folder.path, row: row))
          continue
        case .suggestUpload:
          // A missing cloud name is a manual decision even for an empty file.
          // Only a verified, consented edit below can upload automatically.
          needsReview = true
          continue
        case .offerLocalEdit(let local, let baseline):
          guard let pair, let consent, let identity = local.providerIdentity, !identity.isEmpty,
            let length = local.size, length > 0, let previousSize = baseline.remote.size,
            local != baseline.local,
            row.match == nil
          else {
            needsReview = true
            continue
          }
          guard resourceIDs.insert(Data(baseline.remote.resourceID.utf8)).inserted else {
            throw FolderSyncReview.Failure.invalidEntry
          }
          let fingerprint = Self.editFingerprint(
            pairID: pair.id, consent: consent, path: folder.path, name: row.name,
            identity: identity,
            local: local, length: length, baseline: baseline)
          observations.insert(fingerprint)
          guard prior?.contains(fingerprint) == true else {
            waiting = true
            continue
          }
          // Verification downloads the old version even when the edit is tiny.
          size = max(length, previousSize)
        case .offerServerCopy(let copy):
          guard let baseline = originals[Data(row.name.utf8)],
            copy.previousDownload == nil, copy.local == baseline.local,
            copy.local.providerIdentity?.isEmpty == false, copy.remote != baseline.remote,
            copy.remote.resourceID.utf8.elementsEqual(baseline.remote.resourceID.utf8),
            case .saveServerCopy? = FolderSyncPreview.copy(for: row)
          else {
            needsReview = true
            continue
          }
          guard resourceIDs.insert(Data(copy.remote.resourceID.utf8)).inserted else {
            throw FolderSyncReview.Failure.invalidEntry
          }
          // The saved sibling preserves both originals. They still need review.
          needsReview = true
          size = copy.remote.size
        case .suggestDownload(let source, nil):
          guard resourceIDs.insert(Data(source.resourceID.utf8)).inserted else {
            throw FolderSyncReview.Failure.invalidEntry
          }
          size = row.match == nil ? source.size : nil
        default:
          size = nil
        }
        guard let size, size >= 0
        else {
          needsReview = true
          continue
        }
        // Even a zero-byte copy occupies the batch and prevents an oversized copy from joining it.
        guard copies.count < Self.maximumActions,
          copies.isEmpty || size <= Self.maximumBatchBytes - bytesUsed
        else {
          hasMore = true
          continue
        }
        copies.append(.init(path: folder.path, row: row))
        bytesUsed += size
      }
    }

    self.pairID = pair?.id
    self.editConsent = consent
    self.editSamples =
      observations.isEmpty ? nil : EditSamples(observedAt: now, fingerprints: observations)
    self.waitingForStableEdit = waiting
    self.actions = copies
    self.needsReview = needsReview
    self.hasMore = hasMore || !missing.isEmpty
    self.deviceFolders = copies.isEmpty ? missing : []
  }

  private static func editFingerprint(
    pairID: UUID, consent: UUID, path: FolderSyncPath, name: String, identity: Data,
    local: FolderSyncDecision.Local,
    length: Int64, baseline: FolderSyncDecision.Baseline
  ) -> Data {
    var hash = SHA256()
    let fields = [
      pairID.uuidString, consent.uuidString, name, local.sha256, String(length),
      baseline.local.sha256,
      baseline.remote.resourceID, baseline.remote.etag, String(baseline.remote.size ?? -1),
    ]
    for field in fields {
      hash.update(data: Data(field.utf8))
      hash.update(data: Data([0]))
    }
    hash.update(data: identity)
    hash.update(data: Data([0]))
    for step in path.steps {
      hash.update(data: Data(step.name.utf8))
      hash.update(data: Data([0]))
      hash.update(data: step.localID)
      hash.update(data: Data(step.remoteID.utf8))
      hash.update(data: Data([0]))
    }
    return Data(hash.finalize())
  }

  /// Equality for legacy receipts compares hashes and server versions only.
  /// For an unattended transfer also require the observed size and file identity.
  @MainActor
  public func consume(
    at index: Int, from fresh: FolderSyncPreview,
    pair: FolderSyncPair, revision: UUID
  ) throws -> FolderSyncPreview.Copy {
    guard actions.indices.contains(index) else { throw FolderSyncPreview.Failure.stale }
    let action = actions[index]
    let selected = action.row
    guard pairID == pair.id, pair.automaticDownloads == true, editConsent == pair.editConsent,
      action.path == fresh.path, fresh.path.steps.isEmpty || pair.includesMatchingSubfolders,
      let row = fresh.rows.first(where: { $0.name.utf8.elementsEqual(selected.name.utf8) }),
      row.match == selected.match, row.value == selected.value
    else { throw FolderSyncPreview.Failure.stale }
    switch (selected.value, row.value) {
    case (.suggestDownload(let first, nil), .suggestDownload(let current, nil)):
      guard first.size == current.size else { throw FolderSyncPreview.Failure.stale }
    case (.offerServerCopy(let first), .offerServerCopy(let current)):
      guard pair.syncsEdits, first.remote.size == current.remote.size,
        first.local.size == current.local.size,
        first.local.providerIdentity == current.local.providerIdentity
      else { throw FolderSyncPreview.Failure.stale }
    case (.offerLocalEdit(let first, let original), .offerLocalEdit(let current, let latest)):
      guard original.remote.size == latest.remote.size else {
        throw FolderSyncPreview.Failure.stale
      }
      guard pair.syncsEdits, first.size == current.size, first.providerIdentity != nil,
        first.providerIdentity == current.providerIdentity
      else { throw FolderSyncPreview.Failure.stale }
    default: throw FolderSyncPreview.Failure.manual
    }
    return try fresh.consume(row, pairID: pair.id, revision: revision)
  }

  private static func nameKey(_ name: String) throws -> String {
    let folded = FolderSyncReview.foldedName(name)
    for spelling in [name, folded] {
      guard spelling.utf8.count <= 255,
        spelling == spelling.trimmingCharacters(in: .whitespacesAndNewlines)
      else { throw FolderSyncReview.Failure.invalidEntry }
      do { try EndpointPolicy.validateName(spelling) } catch CloudError.vaultUnsupported {
        // A vault can occupy a name without becoming a copy candidate.
      }
    }
    // An evicted cloud placeholder can occupy the corresponding ordinary name.
    if folded.hasPrefix("."), folded.hasSuffix(".icloud"), folded.count > 8 {
      return String(folded.dropFirst().dropLast(".icloud".count))
    }
    return folded
  }
}
