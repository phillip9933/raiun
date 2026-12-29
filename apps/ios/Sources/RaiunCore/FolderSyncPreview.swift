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
  private let comparedAt: ContinuousClock.Instant
  private nonisolated static let maximumNewFiles = 8
  private nonisolated static let maximumNewBytes: Int64 = 128 * 1_024 * 1_024
  private static let maximumChoices = 256
  private let pendingNames: Set<Data>
  private let verifiedOriginals: [Data: FolderSyncDecision.Baseline]
  private var scanID = UUID()
  private var consumed = false
  private var selection: Row?

  public enum Failure: Error, Equatable { case stale, manual, overlap }

  public nonisolated static func requireTimeRemaining(until deadline: ContinuousClock.Instant?)
    throws
  {
    if let deadline, ContinuousClock.now >= deadline { throw Failure.stale }
  }

  public struct FolderProposal: Identifiable, Sendable {
    public enum Source: Sendable, Hashable {
      case device(Data)
      case cloud(Data)
    }
    public let id = UUID()
    public let name: String
    public let source: Source
    fileprivate let previewID: UUID
    fileprivate struct Approval: Sendable {
      let pairID: UUID
      let parent: FolderSyncPath
      let selectedAt: ContinuousClock.Instant
      let deadline: ContinuousClock.Instant
    }
    fileprivate var approval: Approval?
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

  /// Approve only these empty directories, in the order shown. File transfers
  /// and any contents of a new directory require another comparison.
  public func consumeFolders(
    _ selected: [FolderProposal], pairID: UUID, revision: UUID
  ) throws -> [FolderProposal] {
    let now = ContinuousClock.now
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    guard (1...8).contains(selected.count),
      Set(selected.map(\.id)).count == selected.count,
      Set(selected.map(\.source)).count == selected.count
    else { throw Failure.manual }
    let approval = FolderProposal.Approval(
      pairID: pairID, parent: path, selectedAt: now, deadline: expires)
    var byName: [Data: FolderProposal] = [:]
    for var proposal in selected {
      let key = Data(proposal.name.utf8)
      guard proposal.previewID == id, proposal.approval == nil,
        byName[key] == nil, validGroupedFolder(proposal)
      else { throw Failure.stale }
      proposal.approval = approval
      byName[key] = proposal
    }
    return rows.compactMap { byName[Data($0.name.utf8)] }
  }

  /// The pair revision can advance after each verified creation. The caller
  /// checks that revision and reopens the live source before creating anything.
  public func recheckFolder(_ proposal: FolderProposal) throws -> FolderProposal {
    let now = ContinuousClock.now
    guard !consumed, proposal.previewID != id, now < expires,
      let approval = proposal.approval, now < approval.deadline,
      comparedAt >= approval.selectedAt, approval.pairID == pairID, approval.parent == path,
      validGroupedFolder(proposal)
    else { throw Failure.stale }
    return FolderProposal(
      name: proposal.name, source: proposal.source, previewID: id, approval: approval)
  }

  private func validGroupedFolder(_ proposal: FolderProposal) -> Bool {
    let name = proposal.name
    let key = Data(name.utf8)
    guard path.steps.count < 64, FolderSyncReview.validLocalEditName(name),
      !FolderSyncReview.foldedName(name).hasSuffix(".vault"),
      path.steps.reduce(name.utf8.count, { $0 + $1.name.utf8.count + 1 }) <= 4096,
      !pendingNames.contains(key), verifiedOriginals[key] == nil,
      contains(proposal), uniqueName(name)
    else { return false }
    switch proposal.source {
    case .device(let id):
      return id.count == 32 && !path.steps.contains { $0.localID == id }
    case .cloud(let id):
      guard id.count <= 4096, let remote = String(data: id, encoding: .utf8),
        !remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !remote.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else { return false }
      return !path.steps.contains { $0.remoteID.utf8.elementsEqual(id) }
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
    if let approval = proposal.approval {
      guard ContinuousClock.now < approval.deadline, fresh.comparedAt >= comparedAt,
        fresh.validGroupedFolder(proposal)
      else { throw Failure.stale }
    }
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

  /// Only an ID from this exact comparison may select its original row.
  /// The label is for display. Two folders may contain the same filename.
  public struct NewFileChoice: Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
      fileprivate let batch: UUID
      fileprivate let group: Int
      fileprivate let index: Int
    }
    public let id: ID
    public let path: FolderSyncPath
    public let row: Row

    public var bytes: Int64 {
      Source.cost(row) ?? .max
    }
  }

  public struct NewFileBatch: Identifiable, Sendable {
    public let id: UUID
    public let groups: [SubfolderGroup]
    public let count: Int
    public let bytes: Int64
    public let expires: ContinuousClock.Instant
    fileprivate let previewID: UUID

    public var canSelectAll: Bool {
      count <= FolderSyncPreview.maximumNewFiles && bytes <= FolderSyncPreview.maximumNewBytes
    }

    /// The full comparison can be larger than one copy operation.
    public func permits(_ selected: Set<NewFileChoice.ID>) -> Bool {
      !selected.isEmpty && remainingBytes(after: selected) != nil
    }

    public func availableAdditions(to selected: Set<NewFileChoice.ID>) -> Set<NewFileChoice.ID> {
      guard selected.count < FolderSyncPreview.maximumNewFiles,
        let remaining = remainingBytes(after: selected)
      else { return [] }
      return Set(
        choices.compactMap { choice in
          !selected.contains(choice.id) && choice.bytes <= remaining ? choice.id : nil
        })
    }

    private func remainingBytes(after selected: Set<NewFileChoice.ID>) -> Int64? {
      guard selected.count <= FolderSyncPreview.maximumNewFiles else { return nil }
      var remaining = FolderSyncPreview.maximumNewBytes
      var matched = 0
      for choice in choices where selected.contains(choice.id) {
        guard choice.bytes >= 0, choice.bytes <= remaining else { return nil }
        matched += 1
        remaining -= choice.bytes
      }
      return matched == selected.count ? remaining : nil
    }

    public var choices: [NewFileChoice] {
      groups.enumerated().flatMap { groupIndex, group in
        group.rows.enumerated().map { rowIndex, row in
          NewFileChoice(
            id: .init(batch: id, group: groupIndex, index: rowIndex),
            path: group.path, row: row)
        }
      }
    }
  }

  public typealias SubfolderBatch = NewFileBatch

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
      batch: newFileBatch(tree, localRoots: localRoots, remoteRoots: remoteRoots))
  }

  private struct Source {
    enum Identity: Hashable {
      case local(Data)
      case remote(Data)
    }
    let identities: [Identity]
    let size: Int64
    let sibling: String?

    static func cost(_ row: Row) -> Int64? {
      switch row.value {
      case .suggestUpload(let local, nil): return local.size
      case .suggestDownload(let remote, nil): return remote.size
      case .offerLocalEdit(let local, let previous):
        // Verify the previous cloud file even if the replacement is tiny.
        guard let bytes = local.size, bytes > 0, let old = previous.remote.size else { return nil }
        return max(bytes, old)
      case .offerServerCopy(let copy): return copy.remote.size
      default: return nil
      }
    }

    init?(_ row: Row, original: FolderSyncDecision.Baseline?) {
      guard let bytes = Self.cost(row), bytes <= FolderSyncPreview.maximumNewBytes,
        FolderSyncReview.validLocalEditName(row.name),
        !FolderSyncReview.foldedName(row.name).hasSuffix(".vault"),
        let action = FolderSyncPreview.copy(for: row)
      else { return nil }
      size = bytes
      switch action {
      case .upload(let local):
        guard original == nil, row.match == nil, let id = local.providerIdentity, !id.isEmpty
        else { return nil }
        identities = [.local(id)]
        sibling = nil
      case .download(let remote):
        guard original == nil, row.match == nil else { return nil }
        identities = [.remote(Data(remote.resourceID.utf8))]
        sibling = nil
      case .uploadEdit(let local, let previous):
        guard original == previous, row.match == nil,
          let id = local.providerIdentity, !id.isEmpty
        else { return nil }
        identities = [.local(id), .remote(Data(previous.remote.resourceID.utf8))]
        sibling = nil
      case .saveServerCopy(let copy):
        // A server-copy offer alone can also mean two edits or no common baseline.
        guard let original, copy.previousDownload == nil, copy.local == original.local,
          copy.remote != original.remote,
          copy.remote.resourceID.utf8.elementsEqual(original.remote.resourceID.utf8),
          let id = copy.local.providerIdentity, !id.isEmpty, copy.local.size != nil,
          let match = row.match, match.local == copy.local, match.remote == copy.remote,
          match.local.providerIdentity == id, match.local.size == copy.local.size,
          match.remote.size == copy.remote.size
        else { return nil }
        identities = [.local(id), .remote(Data(copy.remote.resourceID.utf8))]
        sibling = copy.destinationName
      case .restoreCloud, .restoreDevice, .saveCloudRecoveryCopy: return nil
      }
    }

    func unique(in counts: [Identity: Int]) -> Bool {
      identities.allSatisfy { counts[$0] == 1 }
    }
  }

  private func source(for row: Row) -> Source? {
    let key = Data(row.name.utf8)
    guard !pendingNames.contains(key) else { return nil }
    return Source(row, original: verifiedOriginals[key])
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

  private static func versions(of row: Row) -> (
    FolderSyncDecision.Local?, FolderSyncDecision.Remote?
  ) {
    switch row.value {
    case .suggestUpload(let local, let remote): (local, remote)
    case .suggestDownload(let remote, let local): (local, remote)
    case .offerLocalEdit(let local, let previous): (local, previous.remote)
    case .offerServerCopy(let copy): (copy.local, copy.remote)
    case .offerDeviceRestore(let saved), .offerCloudRestore(let saved),
      .offerCloudRecoveryCopy(let saved):
      (saved.local, saved.remote)
    default: (row.match?.local, row.match?.remote)
    }
  }

  // Long-lived receipts compare by digest and server revision. An open review
  // also binds the transient provider identity and lengths it actually saw.
  private static func sameObservation(_ lhs: Row, _ rhs: Row) -> Bool {
    guard lhs.name.utf8.elementsEqual(rhs.name.utf8), lhs.value == rhs.value,
      lhs.match == rhs.match
    else { return false }
    let (leftLocal, leftRemote) = versions(of: lhs)
    let (rightLocal, rightRemote) = versions(of: rhs)
    return leftLocal?.providerIdentity == rightLocal?.providerIdentity
      && leftLocal?.size == rightLocal?.size && leftRemote?.size == rightRemote?.size
  }

  private func sourceCounts(_ counts: inout [Source.Identity: Int]) {
    for row in rows {
      let (local, remote) = Self.versions(of: row)
      if let id = local?.providerIdentity { counts[.local(id), default: 0] += 1 }
      if let id = remote?.resourceID { counts[.remote(Data(id.utf8)), default: 0] += 1 }
    }
  }

  public private(set) lazy var directBatch: NewFileBatch? = newFileBatch(
    [self], localRoots: [], remoteRoots: [], direct: true)

  private func newFileBatch(
    _ tree: [FolderSyncPreview], localRoots: [Data], remoteRoots: [String], direct: Bool = false
  ) -> NewFileBatch? {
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
    for folder in tree.dropFirst(direct ? 0 : 1) {
      var selected: [Row] = []
      // Compute equivalent names once per directory, even for a full review page.
      var names: [String: Int] = [:]
      for row in folder.rows { names[FolderSyncReview.foldedName(row.name), default: 0] += 1 }
      for row in folder.rows {
        guard let source = folder.source(for: row) else {
          // Preserve the all-or-nothing inventory checks for new names.
          if !folder.pendingNames.contains(Data(row.name.utf8)) {
            switch row.value {
            case .suggestUpload(_, nil), .suggestDownload(_, nil): return nil
            default: break
            }
          }
          continue
        }
        guard count < Self.maximumChoices, source.unique(in: counts),
          names[FolderSyncReview.foldedName(row.name)] == 1,
          names[FolderSyncReview.foldedName(".\(row.name).icloud")] == nil
        else { return nil }
        if let sibling = source.sibling {
          let key = FolderSyncReview.foldedName(sibling)
          guard names[key] == nil,
            names[FolderSyncReview.foldedName(".\(sibling).icloud")] == nil
          else { return nil }
          names[key] = 1
        }
        selected.append(row)
        count += 1
        bytes += source.size
      }
      if !selected.isEmpty { groups.append(SubfolderGroup(path: folder.path, rows: selected)) }
    }
    guard count >= (direct ? 2 : 1) else { return nil }
    return NewFileBatch(
      id: direct ? id : scanID, groups: groups, count: count, bytes: bytes, expires: deadline,
      previewID: id)
  }

  public func consumeSubfolderBatch(
    _ batch: SubfolderBatch, pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> [SubfolderGroup] {
    guard batch.id == scanID else { throw Failure.stale }
    // The legacy "all new files" action has no approval for replacements or siblings.
    guard
      batch.choices.allSatisfy({ choice in
        switch choice.row.value {
        case .suggestUpload(_, nil), .suggestDownload(_, nil): true
        default: false
        }
      })
    else { throw Failure.manual }
    return try consumeSelectedNewFiles(
      batch, selected: Set(batch.choices.map(\.id)), pairID: pairID, revision: revision, now: now)
  }

  /// Never substitute another file for a missing selection or follow tap order.
  /// One apply consumes the comparison even when some rows were left unchecked.
  public func consumeSelectedNewFiles(
    _ batch: NewFileBatch, selected: Set<NewFileChoice.ID>,
    pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> [SubfolderGroup] {
    guard batch.previewID == id, batch.id == id || batch.id == scanID else { throw Failure.stale }
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    guard now < batch.expires else { throw Failure.stale }
    guard batch.permits(selected) else { throw Failure.manual }
    var remaining = selected
    var groups: [SubfolderGroup] = []
    for (groupIndex, group) in batch.groups.enumerated() {
      var rows: [Row] = []
      for (index, row) in group.rows.enumerated() {
        if remaining.remove(.init(batch: batch.id, group: groupIndex, index: index)) != nil {
          rows.append(row)
        }
      }
      if !rows.isEmpty { groups.append(.init(path: group.path, rows: rows)) }
    }
    guard remaining.isEmpty else { throw Failure.stale }
    return groups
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
    case saveCloudRecoveryCopy(FolderSyncDecision.Baseline)
    case saveServerCopy(FolderSyncDecision.ServerCopy)
  }

  public init(
    pairID: UUID, revision: UUID, rows: [Row], path: FolderSyncPath = .init(),
    pendingNames: Set<Data> = [],
    verifiedOriginals: [Data: FolderSyncDecision.Baseline] = [:],
    now: ContinuousClock.Instant = .now
  ) {
    self.pendingNames = pendingNames
    self.verifiedOriginals = verifiedOriginals
    self.pairID = pairID
    self.revision = revision
    self.rows = rows
    self.path = path
    comparedAt = now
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
    case .offerCloudRecoveryCopy(let saved):
      guard FolderSyncReview.validLocalEditName(row.name), saved.local.providerIdentity != nil,
        saved.local.size != nil
      else { return nil }
      return .saveCloudRecoveryCopy(saved)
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
      let key = Data(row.name.utf8)
      guard !pendingNames.contains(key), verifiedOriginals[key] == nil, Self.copy(for: row) != nil
      else {
        continue
      }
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
        // A sibling name becoming occupied does not change either original.
        guard let left = lhs.match, let right = rhs.match else { return false }
        return lhs.name.utf8.elementsEqual(rhs.name.utf8) && left == right
          && left.local.providerIdentity == right.local.providerIdentity
          && left.local.size == right.local.size && left.remote.size == right.remote.size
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
        guard requireIdentity else {
          switch current.value {
          case .suggestUpload(_, nil), .suggestDownload(_, nil):
            let key = Data(current.name.utf8)
            return !pendingNames.contains(key) && verifiedOriginals[key] == nil
          default: return false
          }
        }
        guard Self.sameObservation(selected, current), let source = source(for: current),
          source.unique(in: counts), uniqueName(selected.name)
        else { return false }
        if let sibling = source.sibling {
          let key = FolderSyncReview.foldedName(sibling)
          let placeholder = FolderSyncReview.foldedName(".\(sibling).icloud")
          guard
            !rows.contains(where: {
              let name = FolderSyncReview.foldedName($0.name)
              return name == key || name == placeholder
            })
          else { return false }
        }
        return true
      })
    else { throw Failure.stale }
    switch Self.copy(for: first) {
    case .upload(let local)?: return .upload(local)
    case .download(let remote)?: return .download(remote)
    case .uploadEdit(let local, let previous)? where requireIdentity:
      return .uploadEdit(local: local, previous: previous)
    case .saveServerCopy(let copy)? where requireIdentity: return .saveServerCopy(copy)
    default: throw Failure.manual
    }
  }

  public func consume(
    _ row: Row, pairID: UUID, revision: UUID, now: ContinuousClock.Instant = .now
  ) throws -> Copy {
    try beginConsumption(pairID: pairID, revision: revision, now: now)
    guard
      rows.contains(where: { Self.sameObservation($0, row) })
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
    guard let selection, Self.sameObservation(selection, row), now < expires, self !== fresh,
      !fresh.consumed, now < fresh.expires, fresh.pairID == pairID,
      fresh.revision == revision, fresh.path == path,
      fresh.rows.contains(where: { Self.sameObservation($0, row) })
    else { throw Failure.stale }
  }
}
