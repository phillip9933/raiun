import Foundation

/// A short-lived review, scoped to one vault folder and one saved Photos cutoff.
/// Source identity is independent of the display name and never used as a DAV path.
public struct EncryptedPhotoPage: Sendable {
  public struct Item: Identifiable, Sendable {
    public let id = UUID()
    public let original: PhotoBackupOriginal
    public let label: String
    public let receipt: EncryptedCameraUploadID
    private let identity: String
    private let selection: EncryptedCameraBackupPlan.Selection
    private let created: Date

    fileprivate init(
      original: PhotoBackupOriginal, label: String, created: Date,
      setup: EncryptedCameraBackupPlan.Setup, selection: EncryptedCameraBackupPlan.Selection
    ) throws {
      let digest = try PhotoBackupBaseline.digest(original.assetIdentifier)
      let key = "photos-v1/" + original.resource.kind.rawValue + "/" + digest
      self.original = original
      self.label = label
      self.created = created
      self.selection = selection
      self.identity = key
      receipt = setup.uploadID(forIdentity: key)
    }

    /// PhotoKit supplies no reliable length until the original has been read.
    public func admit(byteCount: Int64) throws -> EncryptedCameraSelection {
      guard (1...EncryptedCameraSelection.maximumBytes).contains(byteCount)
      else { throw EncryptedCameraCreateError.invalidStage }
      let file = EncryptedCameraBackupPlan.File(
        id: identity, path: [label], media: original.resource.kind == .photo ? .photo : .video,
        size: byteCount, modified: original.modified ?? created, locallyAvailable: true)
      return EncryptedCameraSelection(file: file, plan: selection)
    }
  }

  let setup: EncryptedCameraBackupPlan.Setup
  let last: PhotoBackupPageCursor?
  public let hasMore: Bool
  public let items: [Item]
  public let skipped: Int

  /// Browsing can continue without committing a new backup position.
  public var nextReviewCursor: PhotoBackupPageCursor? { hasMore ? last : nil }

  public init(
    rows: [PhotoBackupSchedulePage.Asset], access: PhotoBackupAccess,
    setup: EncryptedCameraBackupPlan.Setup, account: CloudAccount,
    destination: EncryptedDirectory, proof: Data, observedAt now: Date, moreAssets: Bool = false
  ) throws {
    guard access == .full else { throw PhotoBackupReviewError.permission }
    let selection = try setup.photoSelection(
      account: account, destination: destination, proof: proof)
    guard now >= setup.activatedAt, now.timeIntervalSinceReferenceDate.isFinite,
      rows.count <= PhotoBackupSchedulePage.maximumPageAssets,
      zip(rows, rows.dropFirst()).allSatisfy({ $0.cursor < $1.cursor })
    else { throw EncryptedCameraBackupPlan.Failure.changedSelection }
    var items: [Item] = []
    var skipped = 0
    var last: PhotoBackupPageCursor?
    for row in rows {
      try Task.checkCancellation()
      guard let asset = row.metadata else {
        skipped += 1
        last = row.cursor
        continue
      }
      guard try PhotoBackupPageCursor(identifier: asset.identifier) == row.cursor,
        let date = asset.created, date > setup.activatedAt, date <= now,
        asset.modified.map({ $0 <= now && $0.timeIntervalSinceReferenceDate.isFinite }) ?? true
      else { throw PhotoBackupReviewError.invalidMetadata }
      do {
        let originals = try PhotoBackupReview.validatedOriginals(asset)
        guard items.count + originals.count <= PhotoBackupSchedulePage.maximumPageResources else {
          break
        }
        // Keep a Live Photo together in review. Each original has its own receipt.
        let group = try originals.map { resource, label in
          guard EncryptedCameraUniqueName.supports(label) else {
            throw PhotoBackupReview.Issue.unsafeMetadata
          }
          return try Item(
            original: PhotoBackupOriginal(
              assetIdentifier: asset.identifier,
              resource: resource, created: date, modified: asset.modified), label: label,
            created: date, setup: setup, selection: selection)
        }
        items.append(contentsOf: group)
      } catch is PhotoBackupReview.Issue {
        skipped += 1
      }
      last = row.cursor
    }
    self.items = items
    self.setup = setup
    self.skipped = skipped
    self.last = last
    self.hasMore = last != nil && (moreAssets || last != rows.last?.cursor)
  }
}
