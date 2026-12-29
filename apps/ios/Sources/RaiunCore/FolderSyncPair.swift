import Foundation

/// Sync pairs are never offered to the one-way backup runner.
public struct FolderSyncPair: Codable, Identifiable, Sendable {
  public let id: UUID
  public let name: String
  public let source: FolderBackupSource
  public let space: CloudSpace
  public let folder: URL
  public let folderID: String
  public let lineage: [Data]
  public private(set) var lastVerifiedCopy: Date?
  public private(set) var automaticDownloads: Bool?
  private var automaticDownloadsRequireCharging: Bool?
  // A foreground schedule must never acquire background writes through an upgrade.
  public private(set) var backgroundConsent: UUID?
  private var automaticMatchingSubfolders: Bool?
  private var automaticCreateDeviceFolders: Bool?

  /// An interrupted mkdir must not turn into an ordinary matching folder on restart.
  private struct PendingDeviceFolder: Codable, Sendable {
    let parent: FolderSyncPath
    let name: String
    let remoteID: Data
    let revision: UUID
  }
  private var pendingDeviceFolder: PendingDeviceFolder?
  public var hasPendingDeviceFolder: Bool { pendingDeviceFolder != nil }
  public var hasUnconfirmedOperation: Bool {
    func pending(_ receipt: Receipt) -> Bool {
      receipt.digest == nil || receipt.editInFlight != nil
    }
    return hasPendingDeviceFolder || receipts.contains(where: pending)
      || branches?.contains { $0.receipts.contains(where: pending) } == true
  }

  public var createsDeviceFolders: Bool {
    includesMatchingSubfolders && automaticCreateDeviceFolders == true
  }

  public var includesMatchingSubfolders: Bool {
    automaticDownloads == true && automaticMatchingSubfolders == true
  }
  fileprivate var needsSubfolderAutomationSupport: Bool {
    automaticMatchingSubfolders == true
      || (branches ?? []).contains { $0.receipts.contains { $0.editInFlight != nil } }
  }
  // Every opt-in gets a new identity so evidence from an old schedule expires.
  private(set) var editConsent: UUID?
  public var syncsEdits: Bool { automaticDownloads == true && editConsent != nil }
  fileprivate var needsEditSupport: Bool {
    editConsent != nil || receipts.contains { $0.editInFlight != nil }
  }

  /// Older consent records did not specify a charging restriction.
  public var requiresCharging: Bool {
    automaticDownloads == true && automaticDownloadsRequireCharging == true
  }
  private var receipts: [Receipt] = []
  // Optional for pairs saved before conflict copies were available.
  private var serverCopies: [Receipt]?
  private var cloudRecoveries: [FolderSyncCloudRecoveryReceipt]?
  private static let maximumCloudRecoveries = 128

  private struct Branch: Codable, Sendable {
    let path: FolderSyncPath
    let receipts: [Receipt]
    let serverCopies: [Receipt]?
  }
  private var branches: [Branch]?
  fileprivate var hasBranches: Bool { branches?.isEmpty == false }
  private static let maximumBranches = 256

  public init(
    name: String, source: FolderBackupSource, space: CloudSpace, folder: URL,
    folderID: String, lineage: [Data]
  ) {
    id = UUID()
    self.name = name
    self.source = source
    self.space = space
    self.folder = folder
    self.folderID = folderID
    self.lineage = lineage
  }

  private struct Receipt: Codable, Sendable {
    let name: String
    let digest: String?
    let resourceID: String?
    let etag: String?
    enum PendingEdit: String, Codable, Sendable { case upload, serverCopy }
    var editInFlight: PendingEdit?

    func history() throws -> FolderSyncReview.Entry<FolderSyncReview.History> {
      try EndpointPolicy.validateName(name)
      guard name.utf8.count <= 255 else { throw FolderBackupProfileError.invalidProfile }
      if digest == nil && resourceID == nil && etag == nil {
        guard editInFlight == nil else { throw FolderBackupProfileError.invalidProfile }
        return .init(name: name, value: .init(baseline: nil, pendingDownload: true))
      }
      guard let digest, let resourceID,
        let local = FolderSyncDecision.Local(sha256: digest),
        let remote = FolderSyncDecision.Remote(resourceID: resourceID, etag: etag)
      else { throw FolderBackupProfileError.invalidProfile }
      return .init(
        name: name,
        value: .init(
          baseline: .init(local: local, remote: remote), pendingDownload: false,
          pendingEdit: editInFlight != nil))
    }
  }

  /// Each component has exactly one parent and spelling on both sides. A
  /// renamed, moved, or recreated folder needs a new review outside this pair.
  private func branchIndex(for path: FolderSyncPath) throws -> Int? {
    guard !path.steps.isEmpty else { return nil }
    guard
      path.steps.allSatisfy({
        $0.localID != lineage.first && !$0.remoteID.utf8.elementsEqual(folderID.utf8)
      })
    else { throw FolderSyncPreview.Failure.stale }
    let pathLocal = Set(path.steps.map(\.localID))
    let pathRemote = Set(path.steps.map { Data($0.remoteID.utf8) })
    var found: Int?
    for (index, branch) in (branches ?? []).enumerated() {
      let other = branch.path.steps
      var depth = 0
      while depth < min(other.count, path.steps.count), other[depth] == path.steps[depth] {
        depth += 1
      }
      if depth == path.steps.count && depth == other.count {
        guard found == nil else { throw FolderBackupProfileError.invalidProfile }
        found = index
      }
      if depth < min(other.count, path.steps.count),
        FolderSyncReview.foldedName(other[depth].name)
          == FolderSyncReview.foldedName(path.steps[depth].name)
      {
        throw FolderSyncPreview.Failure.stale
      }
      guard
        !other.dropFirst(depth).contains(where: {
          pathLocal.contains($0.localID) || pathRemote.contains(Data($0.remoteID.utf8))
        })
      else { throw FolderSyncPreview.Failure.stale }
    }
    return found
  }

  private func reservedFolders(in path: FolderSyncPath) -> [String] {
    (branches ?? []).compactMap {
      guard $0.path.steps.starts(with: path.steps) else { return nil }
      return $0.path.steps.dropFirst(path.steps.count).first?.name
    }
  }

  public func compare(
    local: FolderSyncReview.Inventory<FolderSyncDecision.Local>,
    remote: FolderSyncReview.Inventory<FolderSyncDecision.Remote>,
    offerCloudRestore: Bool = false, offerLocalEdits: Bool = false, path: FolderSyncPath = .init(),
    automatic: Bool = false, offerCloudRecovery: Bool = false
  ) throws -> [FolderSyncPreview.Row] {
    let index = try branchIndex(for: path)
    let records = path.steps.isEmpty ? receipts : (index.flatMap { branches?[$0].receipts } ?? [])
    let history = try records.map { try $0.history() }
    let copies = path.steps.isEmpty ? serverCopies : index.flatMap { branches?[$0].serverCopies }
    let canRecord = canRecordHistory(in: path, branchIndex: index)
    var rows = try FolderSyncReview.compare(
      local: local, remote: remote, history: history,
      offerServerCopies: canRecord, serverCopies: try Self.copyEvidence(copies),
      offerCloudRestore: offerCloudRestore, offerLocalEdits: offerLocalEdits,
      reservedFolders: reservedFolders(in: path),
      offerMissingFolders: (branches?.count ?? 0) < Self.maximumBranches && path.steps.count < 64)
    if offerCloudRecovery && !automatic && canRecord {
      rows = recoveryRows(rows, local: local, remote: remote, history: history, path: path)
    }
    let interrupted =
      automatic
      ? Set(history.filter { $0.value.pendingDownload }.map { Data($0.name.utf8) }) : []
    let uncertainEdits =
      automatic
      ? Set(history.filter { $0.value.pendingEdit }.map { Data($0.name.utf8) }) : []
    guard !canRecord || !interrupted.isEmpty || !uncertainEdits.isEmpty else { return rows }
    return rows.map { row in
      if uncertainEdits.contains(Data(row.name.utf8)) {
        return .init(name: row.name, value: .awaitingVerification)
      }
      // An interrupted publication requires an explicit retry, even if the device name is vacant.
      if interrupted.contains(Data(row.name.utf8)) {
        return .init(name: row.name, value: .conflict(.interruptedDownload))
      }
      // Keep the folder browsable when a successful copy would have nowhere to save its receipt.
      if !canRecord, FolderSyncPreview.copy(for: row) != nil {
        return .init(name: row.name, value: .awaitingVerification)
      }
      return row
    }
  }

  private func recoveryRows(
    _ rows: [FolderSyncPreview.Row], local: FolderSyncReview.Inventory<FolderSyncDecision.Local>,
    remote: FolderSyncReview.Inventory<FolderSyncDecision.Remote>,
    history: [FolderSyncReview.Entry<FolderSyncReview.History>], path: FolderSyncPath
  ) -> [FolderSyncPreview.Row] {
    let prior = Dictionary(uniqueKeysWithValues: history.map { (Data($0.name.utf8), $0.value) })
    let phone = Dictionary(
      uniqueKeysWithValues: local.entries.map { (Data($0.name.utf8), $0.value) })
    let cloud = Dictionary(
      uniqueKeysWithValues: remote.entries.map { (Data($0.name.utf8), $0.value) })
    let cloudNames = Set(remote.entries.map { FolderSyncReview.foldedName($0.name) })
    let cloudIDs = Set(
      remote.entries.compactMap { entry in
        if case .file(let version) = entry.value { return Data(version.resourceID.utf8) }
        return nil
      })
    let localNames = Set(local.entries.map { FolderSyncReview.foldedName($0.name) })
    return rows.map { row in
      let key = Data(row.name.utf8)
      let folded = FolderSyncReview.foldedName(row.name)
      let placeholder = FolderSyncReview.foldedName(".\(row.name).icloud")
      guard row.value == .conflict(.previousCopyMissing),
        FolderSyncReview.validLocalEditName(row.name),
        !cloudNames.contains(folded), !cloudNames.contains(placeholder),
        !localNames.contains(placeholder),
        let history = prior[key], !history.pendingDownload, !history.pendingEdit,
        let baseline = history.baseline, case .file(let current)? = phone[key],
        !cloudIDs.contains(Data(baseline.remote.resourceID.utf8)),
        current == baseline.local, current.providerIdentity != nil, current.size != nil
      else { return row }
      if let saved = cloudRecoveries?.first(where: {
        $0.matches(path: path, name: row.name, baseline: baseline)
      }) {
        let confirmed: Bool
        if case .file(let version)? = cloud[Data(saved.destination.utf8)] {
          confirmed = saved.verified?.matches(version) == true
        } else {
          confirmed = false
        }
        return .init(
          name: row.name,
          value: .cloudRecoveryCopyRecorded(name: saved.destination, confirmed: confirmed))
      }
      guard (cloudRecoveries?.count ?? 0) < Self.maximumCloudRecoveries else { return row }
      return .init(
        name: row.name,
        value: .offerCloudRecoveryCopy(.init(local: current, remote: baseline.remote)))
    }
  }

  /// Interrupted downloads may be retried individually. Never include a
  /// pending receipt in a new-file group from the same manual comparison.
  public func pendingFileNames(in path: FolderSyncPath) throws -> Set<Data> {
    let index = try branchIndex(for: path)
    let records = path.steps.isEmpty ? receipts : (index.flatMap { branches?[$0].receipts } ?? [])
    return Set(
      records.compactMap { receipt in
        receipt.digest == nil || receipt.editInFlight != nil ? Data(receipt.name.utf8) : nil
      })
  }

  /// A manual server-copy offer can also represent two conflicting edits or a
  /// missing baseline. Only a verified, unchanged device original permits an
  /// automatic sibling. A missing copy of a previously saved version is manual.
  func eligibleCloudEdits(in path: FolderSyncPath) throws -> [Data: FolderSyncDecision.Baseline] {
    guard syncsEdits else { return [:] }
    return try verifiedOriginals(in: path)
  }

  /// Manual review can use the most recent verified pair without enabling
  /// automatic edits. An uncertain receipt must be resolved individually.
  public func verifiedOriginals(in path: FolderSyncPath) throws -> [Data: FolderSyncDecision
    .Baseline]
  {
    let index = try branchIndex(for: path)
    let records = path.steps.isEmpty ? receipts : (index.flatMap { branches?[$0].receipts } ?? [])
    var originals: [Data: FolderSyncDecision.Baseline] = [:]
    for receipt in records where receipt.editInFlight == nil {
      try Task.checkCancellation()
      if let baseline = try receipt.history().value.baseline {
        originals[Data(receipt.name.utf8)] = baseline
      }
    }
    return originals
  }

  fileprivate mutating func setAutomaticDownloads(
    _ enabled: Bool, requiresCharging: Bool, syncEdits: Bool, includeMatchingSubfolders: Bool,
    createDeviceFolders: Bool, allowBackground: Bool
  ) throws {
    guard
      !enabled || !createDeviceFolders || (includeMatchingSubfolders && automaticDownloads != true)
    else { throw FolderSyncPreview.Failure.stale }
    if !enabled { pendingDeviceFolder = nil }
    automaticCreateDeviceFolders = enabled && createDeviceFolders ? true : nil
    editConsent = enabled && syncEdits ? UUID() : nil
    automaticMatchingSubfolders = enabled && includeMatchingSubfolders ? true : nil
    backgroundConsent = enabled && allowBackground ? UUID() : nil
    automaticDownloads = enabled
    automaticDownloadsRequireCharging = enabled && requiresCharging
  }

  private func canRecordHistory(in path: FolderSyncPath, branchIndex: Int?) -> Bool {
    path.steps.isEmpty || branchIndex != nil || (branches?.count ?? 0) < Self.maximumBranches
  }

  public func requireFolderCapacity(_ count: Int) throws {
    guard count > 0, count <= Self.maximumBranches - (branches?.count ?? 0) else {
      throw FolderSyncReview.Failure.tooLarge
    }
  }

  /// Refuse even a one-sided proposal when the source could be a renamed
  /// or moved directory, or the new path could not be recorded.
  public func requireNewFolder(
    _ proposal: FolderSyncPreview.FolderProposal, in path: FolderSyncPath
  ) throws {
    try requireVacantHistory(name: proposal.name, in: path)
    switch proposal.source {
    case .device(let id):
      let known = path.steps + (branches ?? []).flatMap(\.path.steps)
      guard id.count == 32, id != lineage.first, !known.contains(where: { $0.localID == id })
      else { throw FolderSyncPreview.Failure.overlap }
    case .cloud(let id):
      try requireNewCloudFolderID(id, in: path)
    }
  }

  private func requireNewCloudFolderID(_ id: Data, in path: FolderSyncPath) throws {
    let known = path.steps + (branches ?? []).flatMap(\.path.steps)
    guard id.count <= 4096, let remote = String(data: id, encoding: .utf8),
      !remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !remote.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      id != Data(folderID.utf8), id != Data(space.rootItemID.utf8),
      !known.contains(where: { Data($0.remoteID.utf8) == id })
    else { throw FolderSyncPreview.Failure.overlap }
  }

  fileprivate mutating func beginDeviceFolder(
    _ proposal: FolderSyncPreview.FolderProposal, parent: FolderSyncPath, revision: UUID
  ) throws {
    guard createsDeviceFolders, !hasPendingDeviceFolder, case .cloud(let remoteID) = proposal.source
    else { throw FolderSyncPreview.Failure.stale }
    try requireNewFolder(proposal, in: parent)
    pendingDeviceFolder = PendingDeviceFolder(
      parent: parent, name: proposal.name, remoteID: remoteID, revision: revision)
  }

  fileprivate mutating func finishDeviceFolder(_ path: FolderSyncPath, revision: UUID) throws {
    guard createsDeviceFolders, let pending = pendingDeviceFolder, pending.revision == revision,
      let leaf = path.steps.last, pending.parent == path.parent,
      pending.name.utf8.elementsEqual(leaf.name.utf8), pending.remoteID == Data(leaf.remoteID.utf8)
    else { throw FolderSyncPreview.Failure.stale }
    try requireVacantHistory(name: pending.name, in: pending.parent)
    try requireNewCloudFolderID(pending.remoteID, in: pending.parent)
    try updateHistory(in: path) { _ in }
    pendingDeviceFolder = nil
  }

  fileprivate func requireVacantHistory(name: String, in path: FolderSyncPath) throws {
    let key = FolderSyncReview.foldedName(name)
    let index = try branchIndex(for: path)
    let previous = path.steps.isEmpty ? receipts : (index.flatMap { branches?[$0].receipts } ?? [])
    let copies = path.steps.isEmpty ? serverCopies : index.flatMap { branches?[$0].serverCopies }
    guard (branches?.count ?? 0) < Self.maximumBranches,
      !(previous + (copies ?? [])).contains(where: { FolderSyncReview.foldedName($0.name) == key }),
      !reservedFolders(in: path).contains(where: { FolderSyncReview.foldedName($0) == key }),
      path.steps.count < 64, FolderSyncReview.validLocalEditName(name),
      path.steps.reduce(name.utf8.count, { $0 + $1.name.utf8.count + 1 }) <= 4096
    else { throw FolderSyncPreview.Failure.stale }
  }

  /// Apply the existing receipt rules in isolation, then commit the selected
  /// branch together with the pair revision in a single protected write.
  fileprivate mutating func updateHistory(
    in path: FolderSyncPath, change: (inout FolderSyncPair) throws -> Void
  ) throws {
    guard !path.steps.isEmpty else { return try change(&self) }
    let index = try branchIndex(for: path)
    guard canRecordHistory(in: path, branchIndex: index) else {
      throw FolderSyncReview.Failure.tooLarge
    }
    var scoped = self
    scoped.receipts = index.flatMap { branches?[$0].receipts } ?? []
    scoped.serverCopies = index.flatMap { branches?[$0].serverCopies }
    try change(&scoped)
    let branch = Branch(path: path, receipts: scoped.receipts, serverCopies: scoped.serverCopies)
    var all = branches ?? []
    if let index {
      all[index] = branch
    } else {
      all.append(branch)
    }
    branches = all
    lastVerifiedCopy = scoped.lastVerifiedCopy
    cloudRecoveries = scoped.cloudRecoveries
  }

  fileprivate mutating func reserveCloudRecoveryCopy(
    name: String, baseline: FolderSyncDecision.Baseline, destination: String, path: FolderSyncPath
  ) throws {
    try FolderSyncReview.validateCloudRecoveryDestination(destination)
    let previous = try receipts.first(where: { $0.name.utf8.elementsEqual(name.utf8) })?.history()
      .value
    var records = cloudRecoveries ?? []
    guard FolderSyncReview.validLocalEditName(name), previous?.baseline == baseline,
      previous?.pendingEdit == false, baseline.local.providerIdentity != nil,
      baseline.local.size != nil,
      records.count < Self.maximumCloudRecoveries,
      !records.contains(where: {
        $0.matches(path: path, name: name, baseline: baseline) || $0.destination == destination
      })
    else { throw FolderSyncPreview.Failure.stale }
    records.append(
      FolderSyncCloudRecoveryReceipt(
        path: path, original: name, digest: baseline.local.sha256,
        baseID: baseline.remote.resourceID, baseETag: baseline.remote.etag, destination: destination
      ))
    cloudRecoveries = records
  }

  fileprivate mutating func confirmCloudRecoveryCopy(
    name: String, baseline: FolderSyncDecision.Baseline, destination: String,
    created: FolderSyncDecision.Remote, path: FolderSyncPath
  ) throws {
    guard
      let index = cloudRecoveries?.firstIndex(where: {
        $0.matches(path: path, name: name, baseline: baseline) && $0.destination == destination
      }), cloudRecoveries?[index].verified == nil,
      let size = created.size, size == baseline.local.size,
      !created.resourceID.utf8.elementsEqual(baseline.remote.resourceID.utf8)
    else { throw FolderSyncPreview.Failure.stale }
    cloudRecoveries?[index].verified = .init(
      resourceID: created.resourceID, etag: created.etag, size: size)
  }

  private static func copyEvidence(_ serverCopies: [Receipt]?) throws -> [FolderSyncReview.Entry<
    FolderSyncDecision.Baseline
  >] {
    let records = serverCopies ?? []
    guard records.count <= 10_000, Set(records.map { Data($0.name.utf8) }).count == records.count
    else { throw FolderBackupProfileError.invalidProfile }
    return try records.map { receipt in
      guard receipt.editInFlight == nil, let version = try receipt.history().value.baseline,
        FolderSyncReview.serverCopyName(for: receipt.name, remote: version.remote) != nil
      else { throw FolderBackupProfileError.invalidProfile }
      return .init(name: receipt.name, value: version)
    }
  }

  fileprivate mutating func recordMatches(
    _ matches: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>]
  ) throws {
    guard (1...8).contains(matches.count) else { throw FolderSyncReview.Failure.invalidEntry }
    let existingNames = Dictionary(
      grouping: receipts.map(\.name) + (serverCopies ?? []).map(\.name)
    ) {
      FolderSyncReview.foldedName($0)
    }
    var matchedNames = Set<String>()
    for match in matches {
      try Task.checkCancellation()
      let name = match.name
      guard name.utf8.count <= 255, FolderSyncReview.validLocalEditName(name) else {
        throw FolderSyncReview.Failure.invalidEntry
      }
      let folded = FolderSyncReview.foldedName(name)
      guard matchedNames.insert(folded).inserted,
        existingNames[FolderSyncReview.foldedName(".\(name).icloud")] == nil,
        (existingNames[folded] ?? []).allSatisfy({ $0.utf8.elementsEqual(name.utf8) })
      else { throw FolderSyncReview.Failure.invalidEntry }
      try recordMatch(name: name, verified: match.value)
    }
    try Task.checkCancellation()
  }

  private mutating func recordMatch(name: String, verified: FolderSyncDecision.Baseline) throws {
    let receipt = Receipt(
      name: name, digest: verified.local.sha256, resourceID: verified.remote.resourceID,
      etag: verified.remote.etag)
    let original = receipts.firstIndex { $0.name.utf8.elementsEqual(name.utf8) }
    let sibling = serverCopies?.firstIndex { $0.name.utf8.elementsEqual(name.utf8) }
    let previous = try original.map { try Self.matchBaseline(receipts[$0]) }
    if let sibling, let saved = serverCopies?[sibling] {
      let copied = try Self.matchBaseline(saved)
      try Self.requireConsistentMatch(verified, copied)
      if let previous { try Self.requireConsistentMatch(previous, copied) }
      // Verified originals supersede this sibling receipt. The sibling file stays on the device.
      serverCopies?.remove(at: sibling)
    }
    if let original, let previous {
      try Self.requireConsistentMatch(verified, previous)
      receipts[original] = receipt
    } else {
      guard receipts.count < 10_000 else { throw FolderSyncReview.Failure.tooLarge }
      receipts.append(receipt)
    }
  }

  private static func matchBaseline(_ receipt: Receipt) throws -> FolderSyncDecision.Baseline {
    guard let baseline = try receipt.history().value.baseline else {
      throw FolderSyncPreview.Failure.stale
    }
    return baseline
  }

  private static func requireConsistentMatch(
    _ first: FolderSyncDecision.Baseline, _ second: FolderSyncDecision.Baseline
  ) throws {
    guard first.remote.resourceID.utf8.elementsEqual(second.remote.resourceID.utf8),
      first.remote != second.remote || first.local == second.local
    else { throw FolderSyncPreview.Failure.stale }
  }

  fileprivate mutating func recordServerCopy(
    name: String, verified: FolderSyncDecision.Baseline
  ) throws {
    let receipt = Receipt(
      name: name, digest: verified.local.sha256, resourceID: verified.remote.resourceID,
      etag: verified.remote.etag)
    var records = serverCopies ?? []
    if let index = records.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
      guard let previous = try records[index].history().value.baseline,
        previous.remote.resourceID.utf8.elementsEqual(verified.remote.resourceID.utf8),
        previous.remote != verified.remote || previous.local == verified.local
      else { throw FolderSyncPreview.Failure.stale }
      records[index] = receipt
    } else {
      records.append(receipt)
    }
    serverCopies = records
    _ = try Self.copyEvidence(serverCopies)
    let recoveries = cloudRecoveries ?? []
    guard recoveries.count <= Self.maximumCloudRecoveries,
      Set(recoveries.map(\.destination)).count == recoveries.count
    else { throw FolderBackupProfileError.invalidProfile }
    for recovery in recoveries { try recovery.validate() }
    if let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }),
      receipts[index].editInFlight == .serverCopy
    {
      receipts[index].editInFlight = nil
    }
    lastVerifiedCopy = Date()
  }

  // Only an explicitly reviewed, verified create can replace the old server
  // identity. A stale preview or an outstanding conflict keeps its history.
  fileprivate mutating func recordCloudRestore(
    name: String, previous: FolderSyncDecision.Baseline, created: FolderSyncDecision.Remote
  ) throws {
    guard let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }),
      try receipts[index].history().value.baseline == previous,
      serverCopies?.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) != true
    else { throw FolderSyncPreview.Failure.stale }
    receipts[index] = Receipt(
      name: name, digest: previous.local.sha256, resourceID: created.resourceID, etag: created.etag)
    lastVerifiedCopy = Date()
  }

  fileprivate mutating func markServerCopy(
    name: String, copy: FolderSyncDecision.ServerCopy
  ) throws {
    guard copy.previousDownload == nil,
      let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }),
      receipts[index].editInFlight == nil,
      let baseline = try receipts[index].history().value.baseline,
      baseline.local == copy.local, baseline.remote != copy.remote,
      baseline.remote.resourceID.utf8.elementsEqual(copy.remote.resourceID.utf8),
      !(serverCopies ?? []).contains(where: {
        $0.name.utf8.elementsEqual(name.utf8)
          && $0.etag?.utf8.elementsEqual(copy.remote.etag.utf8) == true
      })
    else { throw FolderSyncPreview.Failure.stale }
    receipts[index].editInFlight = .serverCopy
  }

  fileprivate mutating func markUploadEdit(
    name: String, previous: FolderSyncDecision.Baseline, individualRetry: Bool = false
  ) throws {
    guard let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }),
      receipts[index].editInFlight == nil
        || (individualRetry && receipts[index].editInFlight == .upload),
      try receipts[index].history().value.baseline == previous,
      serverCopies?.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) != true
    else { throw FolderSyncPreview.Failure.stale }
    receipts[index].editInFlight = .upload
  }

  fileprivate mutating func recordLocalEdit(
    name: String, previous: FolderSyncDecision.Baseline, verified: FolderSyncDecision.Baseline
  ) throws {
    guard let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }),
      try receipts[index].history().value.baseline == previous,
      serverCopies?.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) != true,
      verified.remote.resourceID.utf8.elementsEqual(previous.remote.resourceID.utf8),
      verified.remote != previous.remote, verified.local != previous.local
    else { throw FolderSyncPreview.Failure.stale }
    receipts[index] = Receipt(
      name: name, digest: verified.local.sha256, resourceID: verified.remote.resourceID,
      etag: verified.remote.etag)
    lastVerifiedCopy = Date()
  }

  mutating func record(name: String, verified: FolderSyncDecision.Baseline?) throws {
    let receipt = Receipt(
      name: name, digest: verified?.local.sha256, resourceID: verified?.remote.resourceID,
      etag: verified?.remote.etag)
    _ = try receipt.history()
    if let index = receipts.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
      if receipts[index].digest != nil {
        // An explicit restore may reconfirm the same evidence, never replace it.
        guard let verified, try receipts[index].history().value.baseline == verified else {
          throw FolderSyncPreview.Failure.stale
        }
      }
      receipts[index] = receipt
    } else {
      guard receipts.count < 10_000 else { throw FolderSyncReview.Failure.tooLarge }
      receipts.append(receipt)
    }
    if verified != nil { lastVerifiedCopy = Date() }
  }

  func validate(account: CloudAccount) throws {
    guard backgroundConsent == nil || automaticDownloads == true,
      editConsent == nil || automaticDownloads == true,
      automaticMatchingSubfolders != true || automaticDownloads == true,
      automaticCreateDeviceFolders != true || includesMatchingSubfolders,
      !hasPendingDeviceFolder || createsDeviceFolders,
      space.isPersonal == true || space.isProject == true,
      (1...256).contains(lineage.count), lineage.allSatisfy({ $0.count == 32 }),
      receipts.count <= 10_000, Set(receipts.map { Data($0.name.utf8) }).count == receipts.count
    else { throw FolderBackupProfileError.invalidProfile }
    try FolderBackupProfile(
      name: name, source: source, space: space, destination: folder, destinationItemID: folderID,
      exclusions: "", dateOrganization: "NONE", timeZoneIdentifier: "UTC"
    ).validate(for: account)
    for receipt in receipts { _ = try receipt.history() }
    _ = try Self.copyEvidence(serverCopies)
    guard (branches?.count ?? 0) <= Self.maximumBranches else {
      throw FolderBackupProfileError.invalidProfile
    }
    for branch in branches ?? [] {
      guard !branch.path.steps.isEmpty, branch.receipts.count <= 10_000,
        Set(branch.receipts.map { Data($0.name.utf8) }).count == branch.receipts.count
      else { throw FolderBackupProfileError.invalidProfile }
      for receipt in branch.receipts { _ = try receipt.history() }
      _ = try Self.copyEvidence(branch.serverCopies)
    }
    if let pending = pendingDeviceFolder {
      try requireVacantHistory(name: pending.name, in: pending.parent)
      try requireNewCloudFolderID(pending.remoteID, in: pending.parent)
    }
  }

  public static func overlaps(_ lhs: [Data], _ rhs: [Data]) -> Bool {
    guard hasUsableLineage(lhs), hasUsableLineage(rhs),
      let leftLeaf = lhs.last, let rightLeaf = rhs.last
    else { return true }
    // The first fingerprint identifies the directory even through a different provider path.
    return lhs.first == rhs.first
      || lhs.dropFirst().contains(rightLeaf) || rhs.dropFirst().contains(leftLeaf)
  }

  fileprivate static func hasUsableLineage(_ lineage: [Data]) -> Bool {
    // A reservation needs the directory identity and at least one path component.
    (2...256).contains(lineage.count) && lineage.allSatisfy { $0.count == 32 }
      && Set(lineage).count == lineage.count
  }

  public func overlaps(space other: CloudSpace, folder url: URL) -> Bool {
    guard space.id.utf8.elementsEqual(other.id.utf8) else { return false }
    let a = folder.cloudPathSegments.map(FolderSyncReview.foldedName)
    let b = url.cloudPathSegments.map(FolderSyncReview.foldedName)
    return a.starts(with: b) || b.starts(with: a)
  }
}

public struct SavedSyncPairs: Sendable {
  public let pairs: [FolderSyncPair]
  public let revision: UUID?
}

extension FolderBackupProfileStore {
  private struct SyncRecord: Codable {
    let version: Int
    let accountID: String
    let server: URL
    let revision: UUID
    let pairs: [FolderSyncPair]
  }

  // Older readers must refuse schedules whose restrictions or pending writes they cannot enforce.
  private static func syncVersion(_ pairs: [FolderSyncPair]) -> Int {
    if pairs.contains(where: { $0.backgroundConsent != nil }) { return 7 }
    if pairs.contains(where: { $0.createsDeviceFolders || $0.hasPendingDeviceFolder }) { return 6 }
    if pairs.contains(where: \.needsSubfolderAutomationSupport) { return 5 }
    if pairs.contains(where: \.needsEditSupport) { return 4 }
    if pairs.contains(where: \.requiresCharging) { return 3 }
    return pairs.contains(where: \.hasBranches) ? 2 : 1
  }

  private func syncURL(_ id: String, create: Bool) throws -> URL {
    try path(for: id, create: create).deletingPathExtension().appendingPathExtension("sync.json")
  }

  func removeSyncPairs(accountID: String) throws {
    let url = try syncURL(accountID, create: false)
    guard let attrs = try attributes(url) else { return }
    guard attrs[.type] as? FileAttributeType == .typeRegular else {
      throw FolderBackupProfileError.storage
    }
    try FileManager.default.removeItem(at: url)
  }

  private func syncBytes(_ url: URL) throws -> Data? {
    guard let attrs = try attributes(url) else { return nil }
    guard attrs[.type] as? FileAttributeType == .typeRegular,
      let count = (attrs[.size] as? NSNumber)?.intValue, (1...4_194_304).contains(count)
    else { throw FolderBackupProfileError.invalidProfile }
    let bytes = try Data(contentsOf: url)
    guard bytes.count == count else { throw FolderBackupProfileError.changed }
    return bytes
  }

  public func syncPairs(for account: CloudAccount) throws -> SavedSyncPairs {
    try EndpointPolicy.validate(account.server)
    guard let bytes = try syncBytes(syncURL(account.id, create: false)) else {
      return SavedSyncPairs(pairs: [], revision: nil)
    }
    let record = try JSONDecoder().decode(SyncRecord.self, from: bytes)
    guard record.version == Self.syncVersion(record.pairs),
      record.accountID.utf8.elementsEqual(account.id.utf8),
      record.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      record.pairs.count <= 16, Set(record.pairs.map(\.id)).count == record.pairs.count
    else { throw FolderBackupProfileError.invalidProfile }
    for pair in record.pairs { try pair.validate(account: account) }
    return SavedSyncPairs(pairs: record.pairs, revision: record.revision)
  }

  /// Check only opaque folder fingerprints in other accounts. Never resolve their grants.
  public func hasSyncReservations(account: CloudAccount) throws -> Bool {
    let directory = try syncURL(account.id, create: false).deletingLastPathComponent()
    guard try attributes(directory) != nil else { return false }
    return try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .contains { $0.hasSuffix(".sync.json") }
  }

  public func requireFreeLocalFolder(
    _ lineage: [Data], account: CloudAccount, excluding: UUID? = nil,
    path: FolderSyncPath = .init(),
    additionalIdentity: Data? = nil
  ) throws {
    guard FolderSyncPair.hasUsableLineage(lineage) else { throw FolderSyncPreview.Failure.overlap }
    var identities = Set(path.steps.map(\.localID))
    identities.insert(lineage[0])
    if let additionalIdentity { identities.insert(additionalIdentity) }
    // Decode opaque device fingerprints only. A second grant can resolve to
    // an existing subfolder under an unrelated provider path.
    struct Reservations: Decodable {
      struct Step: Decodable { let localID: Data }
      struct Path: Decodable { let steps: [Step] }
      struct Branch: Decodable { let path: Path }
      struct Pair: Decodable {
        let id: UUID
        let lineage: [Data]
        let branches: [Branch]?
      }
      let pairs: [Pair]
    }
    let own = try syncURL(account.id, create: false)
    let directory = own.deletingLastPathComponent()
    guard try attributes(directory) != nil else { return }
    let urls = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    for url in urls where url.lastPathComponent.hasSuffix(".sync.json") {
      guard let bytes = try syncBytes(url) else { throw FolderBackupProfileError.changed }
      let reservations = try JSONDecoder().decode(Reservations.self, from: bytes)
      for other in reservations.pairs {
        if own.lastPathComponent == url.lastPathComponent && other.id == excluding { continue }
        guard !FolderSyncPair.overlaps(lineage, other.lineage),
          let root = other.lineage.first, !identities.contains(root),
          (other.branches ?? []).allSatisfy({ branch in
            branch.path.steps.allSatisfy {
              $0.localID.count == 32 && !identities.contains($0.localID)
            }
          })
        else {
          throw FolderSyncPreview.Failure.overlap
        }
      }
    }
  }

  public func addSyncPair(_ pair: FolderSyncPair, for account: CloudAccount) throws {
    let saved = try syncPairs(for: account)
    guard saved.pairs.count < 16 else { throw FolderSyncReview.Failure.tooLarge }
    try pair.validate(account: account)
    try requireFreeLocalFolder(pair.lineage, account: account)
    guard
      !saved.pairs.contains(where: {
        $0.id == pair.id || $0.overlaps(space: pair.space, folder: pair.folder)
      })
    else {
      throw FolderSyncPreview.Failure.overlap
    }
    _ = try persistSync(saved.pairs + [pair], account: account)
  }

  public func forgetSyncPair(_ id: UUID, for account: CloudAccount, revision: UUID) throws {
    let saved = try syncPairs(for: account)
    guard saved.revision == revision, saved.pairs.contains(where: { $0.id == id }) else {
      throw FolderSyncPreview.Failure.stale
    }
    _ = try persistSync(saved.pairs.filter { $0.id != id }, account: account)
  }

  public func setAutomaticDownloads(
    _ enabled: Bool, pairID: UUID, for account: CloudAccount, revision: UUID,
    requiresCharging: Bool = false, syncEdits: Bool = false,
    includeMatchingSubfolders: Bool = false,
    createDeviceFolders: Bool = false, allowBackground: Bool = false
  ) throws -> UUID {
    try updatePair(
      pairID, account: account, revision: revision, path: .init(), resolvingPending: !enabled
    ) {
      try $0.setAutomaticDownloads(
        enabled, requiresCharging: requiresCharging, syncEdits: syncEdits,
        includeMatchingSubfolders: includeMatchingSubfolders,
        createDeviceFolders: createDeviceFolders, allowBackground: allowBackground)
    }
  }

  /// Save the exact cloud proposal before touching Files. Only the returned revision
  /// may complete this attempt. A failure leaves automation suspended until disabled.
  public func beginAutomaticDeviceFolder(
    _ id: UUID, proposal: FolderSyncPreview.FolderProposal, parent: FolderSyncPath,
    for account: CloudAccount, revision: UUID
  ) throws -> UUID {
    let pendingRevision = UUID()
    return try updatePair(
      id, account: account, revision: revision, path: .init(), nextRevision: pendingRevision
    ) { pair in
      try requireFreeLocalFolder(pair.lineage, account: account, excluding: id, path: parent)
      try pair.beginDeviceFolder(proposal, parent: parent, revision: pendingRevision)
    }
  }

  public func finishAutomaticDeviceFolder(
    _ id: UUID, path: FolderSyncPath, for account: CloudAccount, revision: UUID
  ) throws -> UUID {
    try updatePair(
      id, account: account, revision: revision, path: .init(), resolvingPending: true
    ) { pair in
      try requireFreeLocalFolder(pair.lineage, account: account, excluding: id, path: path)
      try pair.finishDeviceFolder(path, revision: revision)
    }
  }

  public func recordCreatedSyncFolder(
    _ id: UUID, path: FolderSyncPath, for account: CloudAccount, revision: UUID
  ) throws -> UUID {
    return try updatePair(
      id, account: account, revision: revision, path: path, creatingFolder: true
    ) { _ in }
  }

  public func recordSync(
    _ id: UUID, name: String, verified: FolderSyncDecision.Baseline?,
    for account: CloudAccount, revision: UUID, path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      try $0.record(name: name, verified: verified)
    }
  }

  /// Save one reviewed group after re-verifying identical bytes on both sides.
  public func recordSyncMatches(
    _ id: UUID, matches: [FolderSyncReview.Entry<FolderSyncDecision.Baseline>],
    for account: CloudAccount, revision: UUID, path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      try $0.recordMatches(matches)
    }
  }

  /// If the process ends after exclusive publication, the next pass cannot
  /// distinguish a deleted sibling from a failed rename. Require review.
  public func beginAutomaticServerCopy(
    _ id: UUID, name: String, copy: FolderSyncDecision.ServerCopy,
    for account: CloudAccount, revision: UUID, path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      guard $0.syncsEdits, path.steps.isEmpty || $0.includesMatchingSubfolders else {
        throw FolderSyncPreview.Failure.stale
      }
      try $0.markServerCopy(name: name, copy: copy)
    }
  }

  /// Save the uncertainty before submitting a conditional edit. A verified
  /// response or a later manual reconciliation replaces the marked receipt.
  public func beginAutomaticEdit(
    _ id: UUID, name: String, previous: FolderSyncDecision.Baseline,
    for account: CloudAccount, revision: UUID, path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      guard $0.syncsEdits, path.steps.isEmpty || $0.includesMatchingSubfolders else {
        throw FolderSyncPreview.Failure.stale
      }
      try $0.markUploadEdit(name: name, previous: previous)
    }
  }

  /// Reserve the prior receipt before a manual replacement or a reviewed
  /// server edit. Only a fresh, individual confirmation can retry a lost PUT.
  public func beginReviewedEdit(
    _ id: UUID, name: String, copy: FolderSyncPreview.Copy, grouped: Bool,
    for account: CloudAccount, revision: UUID, path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      switch copy {
      case .uploadEdit(let local, let previous):
        guard local != previous.local else { throw FolderSyncPreview.Failure.stale }
        try $0.markUploadEdit(name: name, previous: previous, individualRetry: !grouped)
      case .saveServerCopy(let sibling) where grouped:
        try $0.markServerCopy(name: name, copy: sibling)
      default:
        throw FolderSyncPreview.Failure.manual
      }
    }
  }

  public func recordLocalEdit(
    _ id: UUID, name: String, previous: FolderSyncDecision.Baseline,
    verified: FolderSyncDecision.Baseline, for account: CloudAccount, revision: UUID,
    path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      try $0.recordLocalEdit(name: name, previous: previous, verified: verified)
    }
  }

  public func recordServerCopy(
    _ id: UUID, name: String, verified: FolderSyncDecision.Baseline,
    for account: CloudAccount, revision: UUID, path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      try $0.recordServerCopy(name: name, verified: verified)
    }
  }

  public func recordCloudRestore(
    _ id: UUID, name: String, previous: FolderSyncDecision.Baseline,
    created: FolderSyncDecision.Remote, for account: CloudAccount, revision: UUID,
    path: FolderSyncPath = .init()
  ) throws -> UUID {
    try updatePair(id, account: account, revision: revision, path: path) {
      try $0.recordCloudRestore(name: name, previous: previous, created: created)
    }
  }

  /// A reservation belongs to this original and version. It survives a lost
  /// response without rewriting the last verified sync baseline.
  public func reserveCloudRecoveryCopy(
    _ id: UUID, name: String, baseline: FolderSyncDecision.Baseline, destination: String,
    for account: CloudAccount, revision: UUID, path: FolderSyncPath, reservation: UUID
  ) throws {
    _ = try updatePair(
      id, account: account, revision: revision, path: path, nextRevision: reservation
    ) {
      try $0.reserveCloudRecoveryCopy(
        name: name, baseline: baseline, destination: destination, path: path)
    }
  }

  public func confirmCloudRecoveryCopy(
    _ id: UUID, name: String, baseline: FolderSyncDecision.Baseline, destination: String,
    created: FolderSyncDecision.Remote, for account: CloudAccount,
    reservation: UUID, path: FolderSyncPath
  ) throws -> UUID {
    try updatePair(id, account: account, revision: reservation, path: path) {
      try $0.confirmCloudRecoveryCopy(
        name: name, baseline: baseline, destination: destination, created: created, path: path)
    }
  }

  private func updatePair(
    _ id: UUID, account: CloudAccount, revision: UUID, path: FolderSyncPath,
    creatingFolder: Bool = false, resolvingPending: Bool = false, nextRevision: UUID = UUID(),
    change: (inout FolderSyncPair) throws -> Void
  ) throws -> UUID {
    let saved = try syncPairs(for: account)
    var pairs = saved.pairs
    guard saved.revision == revision, let index = pairs.firstIndex(where: { $0.id == id }) else {
      throw FolderSyncPreview.Failure.stale
    }
    guard resolvingPending || !pairs[index].hasPendingDeviceFolder else {
      throw FolderSyncPreview.Failure.stale
    }
    if creatingFolder {
      guard let leaf = path.steps.last,
        !leaf.remoteID.utf8.elementsEqual(pairs[index].space.rootItemID.utf8)
      else { throw FolderSyncPreview.Failure.stale }
      try pairs[index].requireVacantHistory(name: leaf.name, in: path.parent)
    }
    if !path.steps.isEmpty {
      try requireFreeLocalFolder(pairs[index].lineage, account: account, excluding: id, path: path)
    }
    try pairs[index].updateHistory(in: path, change: change)
    return try persistSync(pairs, account: account, revision: nextRevision)
  }

  private func persistSync(
    _ pairs: [FolderSyncPair], account: CloudAccount, revision: UUID = UUID()
  ) throws -> UUID {
    let record = SyncRecord(
      version: Self.syncVersion(pairs), accountID: account.id,
      server: account.server, revision: revision, pairs: pairs)
    let bytes = try JSONEncoder().encode(record)
    guard bytes.count <= 4_194_304 else { throw FolderBackupProfileError.storage }
    try bytes.write(
      to: syncURL(account.id, create: true), options: [.atomic, .completeFileProtection])
    return revision
  }
}
