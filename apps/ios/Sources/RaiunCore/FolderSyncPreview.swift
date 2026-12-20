import Foundation

/// A review is consumed before revalidation. A second command always needs a new comparison.
@MainActor
public final class FolderSyncPreview: Identifiable {
  public typealias Row = FolderSyncReview.Entry<FolderSyncDecision>
  public let id = UUID()
  public let path: FolderSyncPath
  public let pairID: UUID
  public let revision: UUID
  public let rows: [Row]
  public let expires: ContinuousClock.Instant
  private static let maximumNewFiles = 8
  private var scanID = UUID()
  private var consumed = false
  private var selection: Row?

  public enum Failure: Error, Equatable { case stale, manual, overlap }

  public struct FolderProposal: Identifiable, Sendable {
    public enum Source: Sendable, Hashable {
      case device(Data)
      case cloud(Data)
    }
    public let id = UUID()
    public let name: String
    public let source: Source
    fileprivate let previewID: UUID
    public var onDevice: Bool {
      if case .cloud = source { return true }
      return false
    }
  }

  public var missingFolders: [Row] {
    rows.filter { $0.value == .missingOnDevice || $0.value == .missingInCloud }
  }

  public func proposal(for row: Row, source: FolderProposal.Source) throws -> FolderProposal {
    let proposal = FolderProposal(name: row.name, source: source, previewID: id)
    guard !consumed, ContinuousClock.now < expires, contains(proposal) else { throw Failure.stale }
    return proposal
  }

  private func contains(_ proposal: FolderProposal) -> Bool {
    let decision: FolderSyncDecision = proposal.onDevice ? .missingOnDevice : .missingInCloud
    return rows.contains {
      $0.name.utf8.elementsEqual(proposal.name.utf8) && $0.value == decision
    }
  }

  public func consumeFolder(
    _ proposal: FolderProposal, against fresh: FolderSyncPreview
  ) throws {
    try beginConsumption(pairID: fresh.pairID, revision: fresh.revision, now: .now)
    guard proposal.previewID == id, contains(proposal), self !== fresh,
      path == fresh.path, !fresh.consumed, ContinuousClock.now < fresh.expires,
      fresh.contains(proposal)
    else { throw Failure.stale }
  }

  /// A summary cannot authorize a copy. Open its exact path for a new review.
  public struct FolderSummary: Sendable {
    public let path: FolderSyncPath
    public let actions: Int
    public let manualChecks: Int
    public let unchanged: Int
  }

  public struct SubfolderGroup: Sendable {
    public let path: FolderSyncPath
    public let rows: [Row]
  }

  public struct SubfolderBatch: Identifiable, Sendable {
    public let id: UUID
    public let groups: [SubfolderGroup]
    public let count: Int
    public let bytes: Int64
    public let expires: ContinuousClock.Instant
    fileprivate let previewID: UUID
  }

  public struct SubfolderReview: Sendable {
    public let summaries: [FolderSummary]
    public let batch: SubfolderBatch?
  }

  private func summary() -> FolderSummary {
    var actions = 0
    var manualChecks = 0
    var unchanged = 0
    for row in rows where row.value != .matchingFolder {
      if Self.copy(for: row) != nil {
        actions += 1
      } else if row.value == .unchanged {
        unchanged += 1
      } else {
        manualChecks += 1
      }
    }
    return FolderSummary(
      path: path, actions: actions, manualChecks: manualChecks, unchanged: unchanged)
  }

  public func matchingSubfolders(
    localRoots: [Data], remoteRoots: [String],
    open: @MainActor (FolderSyncPreview, String) async throws -> FolderSyncPreview
  ) async throws -> [FolderSummary] {
    try await matchingFolderTree(localRoots: localRoots, remoteRoots: remoteRoots, open: open)
      .dropFirst().map { $0.summary() }
  }

  /// The caller must compare interrupted transfers as conflicts, both here and on recheck.
  /// Keep only the exact selected rows, never a child preview that could authorize another copy.
  public func reviewMatchingSubfolders(
    localRoots: [Data], remoteRoots: [String],
    open: @MainActor (FolderSyncPreview, String) async throws -> FolderSyncPreview
  ) async throws -> SubfolderReview {
    let tree = try await matchingFolderTree(
      localRoots: localRoots, remoteRoots: remoteRoots, open: open)
    return SubfolderReview(
      summaries: tree.dropFirst().map { $0.summary() },
      batch: subfolderBatch(tree, localRoots: localRoots, remoteRoots: remoteRoots))
  }

  private struct Source: Equatable {
    enum Identity: Hashable {
      case local(Data)
      case remote(Data)
    }
    let identity: Identity
    let size: Int64
    init?(_ row: Row) {
      guard row.match == nil, FolderSyncReview.validLocalEditName(row.name),
        !FolderSyncReview.foldedName(row.name).hasSuffix(".vault")
      else { return nil }
      switch row.value {
      case .suggestUpload(let version, nil):
        guard let id = version.providerIdentity, !id.isEmpty, let bytes = version.size else {
          return nil
        }
        identity = .local(id)
        size = bytes
      case .suggestDownload(let version, nil):
        guard let bytes = version.size else { return nil }
        identity = .remote(Data(version.resourceID.utf8))
        size = bytes
      default: return nil
      }
    }
  }

  private func uniqueName(_ name: String) -> Bool {
    let key = FolderSyncReview.foldedName(name)
    let placeholder = FolderSyncReview.foldedName(".\(name).icloud")
    var found = false
    for row in rows {
      let folded = FolderSyncReview.foldedName(row.name)
      if folded == placeholder { return false }
      if folded == key {
        guard !found, row.name.utf8.elementsEqual(name.utf8) else { return false }
        found = true
      }
    }
    return found
  }

  private func sourceCounts(_ counts: inout [Source.Identity: Int]) {
    func record(_ local: FolderSyncDecision.Local?, _ remote: FolderSyncDecision.Remote?) {
      if let id = local?.providerIdentity { counts[.local(id), default: 0] += 1 }
      if let id = remote?.resourceID { counts[.remote(Data(id.utf8)), default: 0] += 1 }
    }
    for row in rows {
      switch row.value {
      case .suggestUpload(let local, let remote): record(local, remote)
      case .suggestDownload(let remote, let local):
        record(local, remote)
      case .offerLocalEdit(let local, let previous): record(local, previous.remote)
      case .offerServerCopy(let copy): record(copy.local, copy.remote)
      case .offerDeviceRestore(let saved), .offerCloudRestore(let saved):
        record(saved.local, saved.remote)
      default: record(row.match?.local, row.match?.remote)
      }
    }
  }

  private func subfolderBatch(
    _ tree: [FolderSyncPreview], localRoots: [Data], remoteRoots: [String]
  ) -> SubfolderBatch? {
    var counts: [Source.Identity: Int] = [:]
    for id in localRoots + path.steps.map(\.localID) { counts[.local(id)] = 1 }
    for id in remoteRoots + path.steps.map(\.remoteID) { counts[.remote(Data(id.utf8))] = 1 }
    var deadline = expires
    for folder in tree {
      folder.sourceCounts(&counts)
      if let step = folder.path.steps.last {
        counts[.local(step.localID), default: 0] += 1
        counts[.remote(Data(step.remoteID.utf8)), default: 0] += 1
      }
      deadline = min(deadline, folder.expires)
    }
    var groups: [SubfolderGroup] = []
    var count = 0
    var bytes: Int64 = 0
    for folder in tree.dropFirst() {
      var selected: [Row] = []
      for row in folder.rows {
        switch row.value {
        case .suggestUpload(_, nil), .suggestDownload(_, nil): break
        default: continue
        }
        guard count < Self.maximumNewFiles, let source = Source(row),
          source.size <= 128 * 1024 * 1024 - bytes, counts[source.identity] == 1,
          folder.uniqueName(row.name)
        else { return nil }
        selected.append(row)
        count += 1
        bytes += source.size
      }
      if !selected.isEmpty { groups.append(SubfolderGroup(path: folder.path, rows: selected)) }
    }
    guard count > 0 else { return nil }
    return SubfolderBatch(
      id: scanID, groups: groups, count: count, bytes: bytes, expires: deadline, previewID: id)
  }

  public func consumeSubfolderBatch(
    _ batch: SubfolderBatch, pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> [SubfolderGroup] {
    guard batch.previewID == id, batch.id == scanID else { throw Failure.stale }
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    guard now < batch.expires else { throw Failure.stale }
    return batch.groups
  }

  /// A complete, bounded read of the matching tree, including this folder.
  /// Every copy still needs a fresh comparison of its exact parent.
  public func matchingFolderTree(
    localRoots: [Data], remoteRoots: [String],
    open: @MainActor (FolderSyncPreview, String) async throws -> FolderSyncPreview
  ) async throws -> [FolderSyncPreview] {
    let scan = UUID()
    scanID = scan
    var localIDs = Set(localRoots + path.steps.map(\.localID))
    var remoteIDs = Set((remoteRoots + path.steps.map(\.remoteID)).map { Data($0.utf8) })
    var pending: [(FolderSyncPreview, String)] = []
    var folders = [self]
    var remaining = 10_000

    func requireCurrent() throws {
      try Task.checkCancellation()
      guard scan == scanID, !consumed, ContinuousClock.now < expires else { throw Failure.stale }
    }

    func collect(_ parent: FolderSyncPreview) throws {
      try requireCurrent()
      guard parent.rows.count <= remaining else { throw FolderSyncReview.Failure.tooLarge }
      remaining -= parent.rows.count
      for row in parent.rows where row.value == .matchingFolder {
        guard pending.count < 256, parent.path.steps.count < 64 else {
          throw FolderSyncReview.Failure.tooLarge
        }
        pending.append((parent, row.name))
      }
    }

    try collect(self)
    while folders.count <= pending.count {
      try requireCurrent()
      let (parent, name) = pending[folders.count - 1]
      let child = try await open(parent, name)
      try requireCurrent()
      guard child.pairID == pairID, child.revision == revision,
        !child.consumed, ContinuousClock.now < child.expires,
        let step = child.path.steps.last, child.path.parent == parent.path,
        step.name.utf8.elementsEqual(name.utf8),
        localIDs.insert(step.localID).inserted,
        remoteIDs.insert(Data(step.remoteID.utf8)).inserted
      else { throw Failure.stale }
      try collect(child)
      folders.append(child)
    }
    try requireCurrent()
    guard folders.allSatisfy({ !$0.consumed && ContinuousClock.now < $0.expires }) else {
      throw Failure.stale
    }
    return folders
  }

  public enum Copy: Sendable, Equatable {
    case upload(FolderSyncDecision.Local)
    case uploadEdit(local: FolderSyncDecision.Local, previous: FolderSyncDecision.Baseline)
    case download(FolderSyncDecision.Remote)
    case restoreDevice(FolderSyncDecision.Remote, matching: FolderSyncDecision.Local)
    case restoreCloud(FolderSyncDecision.Local, previous: FolderSyncDecision.Remote)
    case saveServerCopy(FolderSyncDecision.ServerCopy)
  }

  public init(
    pairID: UUID, revision: UUID, rows: [Row], path: FolderSyncPath = .init(),
    now: ContinuousClock.Instant = .now
  ) {
    self.pairID = pairID
    self.revision = revision
    self.rows = rows
    self.path = path
    expires = now.advanced(by: .seconds(180))
  }

  public nonisolated static func copy(for row: Row) -> Copy? {
    guard FolderSyncReview.validCopyName(row.name) else { return nil }
    switch row.value {
    case .suggestUpload(let local, nil): return .upload(local)
    case .offerLocalEdit(let local, let previous):
      guard local != previous.local, FolderSyncReview.validLocalEditName(row.name) else {
        return nil
      }
      return .uploadEdit(local: local, previous: previous)
    case .suggestDownload(let remote, nil): return .download(remote)
    case .offerDeviceRestore(let saved): return .restoreDevice(saved.remote, matching: saved.local)
    case .offerCloudRestore(let saved): return .restoreCloud(saved.local, previous: saved.remote)
    case .offerServerCopy(let copy):
      guard let expected = FolderSyncReview.serverCopyName(for: row.name, remote: copy.remote),
        expected.utf8.elementsEqual(copy.destinationName.utf8)
      else { return nil }
      return .saveServerCopy(copy)
    default: return nil
    }
  }

  public private(set) lazy var newFiles: [Row] = {
    var eligible: [Row] = []
    var remaining: Int64 = 128 * 1024 * 1024
    for row in rows {
      let bytes: Int64?
      switch row.value {
      case .suggestUpload(let version, nil): bytes = version.size
      case .suggestDownload(let version, nil): bytes = version.size
      default: continue
      }
      guard Self.copy(for: row) != nil else { continue }
      guard eligible.count < Self.maximumNewFiles else { return [] }
      let size = bytes ?? Int64(FolderSyncReview.maximumFileBytes)
      guard size <= remaining else { return [] }
      remaining -= size
      eligible.append(row)
    }
    guard !eligible.isEmpty else { return [] }
    let names = Set(eligible.map { FolderSyncReview.foldedName($0.name) })
    guard names.count == eligible.count,
      rows.lazy.filter({ names.contains(FolderSyncReview.foldedName($0.name)) }).count
        == eligible.count
    else { return [] }
    return eligible
  }()

  public func consumeNewFiles(
    pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> [Row] {
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    let eligible = newFiles
    guard eligible.count >= 2 else { throw Failure.manual }
    return eligible
  }

  /// Reading server bytes needs an explicit decision separate from copying.
  /// Never enroll an interrupted download or a replaced remote identity.
  private lazy var matches = rows.filter { $0.match != nil }
  public var matchCandidates: [Row] { matchPage(0) }
  public var matchPageCount: Int {
    (matches.count + Self.maximumNewFiles - 1) / Self.maximumNewFiles
  }

  public func matchPage(_ page: Int) -> [Row] {
    guard page >= 0 && page < matchPageCount else { return [] }
    return Array(matches.dropFirst(page * Self.maximumNewFiles).prefix(Self.maximumNewFiles))
  }

  public func consumeMatchCandidates(
    pairID: UUID, revision: UUID, page: Int = 0, now: ContinuousClock.Instant = .now
  ) throws -> [Row] {
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    let selected = matchPage(page)
    guard !selected.isEmpty else { throw Failure.manual }
    return selected
  }

  public func requireMatchesCurrent(
    _ selected: [Row], pairID: UUID, revision: UUID, deadline: ContinuousClock.Instant,
    path: FolderSyncPath = .init(), page: Int = 0, now: ContinuousClock.Instant = .now
  ) throws {
    let current = matchPage(page)
    guard self.path == path, now < deadline, now < expires, self.pairID == pairID,
      self.revision == revision,
      !selected.isEmpty, selected.count == current.count,
      zip(selected, current).allSatisfy({ lhs, rhs in
        lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.match == rhs.match
      })
    else { throw Failure.stale }
  }

  /// Revalidate every outstanding selection before consuming the current row.
  /// Files that appeared later are never added to the user's reviewed list.
  public func consumeNextNewFile(
    _ pending: ArraySlice<Row>, pairID: UUID, revision: UUID,
    deadline: ContinuousClock.Instant, path: FolderSyncPath = .init(),
    requireIdentity: Bool = false,
    now: ContinuousClock.Instant = .now
  ) throws -> Copy {
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    var counts: [Source.Identity: Int] = [:]
    if requireIdentity { sourceCounts(&counts) }
    guard self.path == path, now < deadline, let first = pending.first,
      pending.count <= Self.maximumNewFiles,
      pending.allSatisfy({ selected in
        guard
          let current = rows.first(where: {
            $0.name.utf8.elementsEqual(selected.name.utf8) && $0.value == selected.value
          })
        else { return false }
        guard requireIdentity else { return true }
        guard let source = Source(selected), Source(current) == source,
          counts[source.identity] == 1, uniqueName(selected.name)
        else { return false }
        return true
      })
    else { throw Failure.stale }
    switch Self.copy(for: first) {
    case .upload(let local)?: return .upload(local)
    case .download(let remote)?: return .download(remote)
    default: throw Failure.manual
    }
  }

  public func consume(
    _ row: Row, pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> Copy {
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    guard
      rows.contains(where: { $0.name.utf8.elementsEqual(row.name.utf8) && $0.value == row.value })
    else { throw Failure.stale }
    guard let copy = Self.copy(for: row) else { throw Failure.manual }
    selection = row
    return copy
  }

  public func consumeAutomaticConsent(
    pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws {
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    guard path.steps.isEmpty else { throw Failure.manual }
  }

  private func beginConsumption(
    pairID: UUID, revision: UUID, now: ContinuousClock.Instant
  ) throws {
    guard !consumed else { throw Failure.stale }
    consumed = true
    guard now < expires, self.pairID == pairID, self.revision == revision else {
      throw Failure.stale
    }
  }

  public func confirm(
    _ row: Row, against fresh: FolderSyncPreview, now: ContinuousClock.Instant = .now
  ) throws {
    defer { selection = nil }
    guard let selection, selection.name.utf8.elementsEqual(row.name.utf8),
      selection.value == row.value, now < expires, self !== fresh,
      fresh.pairID == pairID, fresh.revision == revision, fresh.path == path,
      fresh.rows.contains(where: {
        $0.name.utf8.elementsEqual(row.name.utf8) && $0.value == row.value
      })
    else { throw Failure.stale }
  }
}
