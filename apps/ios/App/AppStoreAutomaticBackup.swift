import Foundation
import RaiunCore
import Synchronization

/// One unresolved source must not prevent unrelated files from being processed.
struct AutomaticBackupNeedsReview: Error {
  let reason: BackupCheckSchedule.Status
  init(_ reason: BackupCheckSchedule.Status = .review) { self.reason = reason }
}

enum AutomaticBackupLimits {
  static let maximumFileBytes: Int64 = 8 * 1_024 * 1_024 * 1_024

  static func folderCandidates(_ candidates: [FolderBackupPreparation.Candidate]) -> (
    eligible: [FolderBackupPreparation.Candidate], needsReview: Bool
  ) {
    // A known oversized source must not consume a destination or stop the pass.
    let eligible = candidates.filter { $0.source.size <= maximumFileBytes }
    return (eligible, eligible.count != candidates.count)
  }
}

private struct AutomaticBackupItem: Sendable {
  let source: UniqueBackupUpload.Source
  let original: URL
  let identity: [String]
  let revision: [String]

  static func stamp(_ date: Date?) -> String {
    date.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "-"
  }
}

private struct AutomaticBackupPlan: Sendable {
  let space: CloudSpace
  let base: URL
  let baseID: String
  let allowFolderCreation: Bool
  let unmetered: Bool
  let mode: InitialBackup
  let items: [AutomaticBackupItem]
  let needsReview: Bool
}

extension AppStore {
  func runAutomaticFolderBackup(
    _ preparation: FolderBackupPreparation, profile: FolderBackupProfile, revision: UUID,
    context: AccountSearchContext, current: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> Int {
    guard current(), profile.automaticUploadID != nil, !profile.paused,
      preparation.profileID == profile.id, let baseID = profile.destinationItemID
    else { throw FolderBackupProfileError.changed }
    let account = try folderBackupsAccount(context)
    try await checkBackupAgainstSync(profile, account: account)
    let candidates = AutomaticBackupLimits.folderCandidates(preparation.candidates)
    let items = candidates.eligible.map {
      AutomaticBackupItem(
        source: .file($0.source, grant: profile.source), original: $0.destination,
        identity: ["folder", profile.id.uuidString] + $0.source.relativePath,
        revision: [String($0.source.size), AutomaticBackupItem.stamp($0.source.lastModified)])
    }
    let plan = AutomaticBackupPlan(
      space: profile.space, base: profile.destination, baseID: baseID,
      allowFolderCreation: profile.allowsAutomaticFolderCreation,
      unmetered: profile.unmeteredOnly, mode: profile.initialBackup, items: items,
      needsReview: candidates.needsReview)
    return try await runAutomaticBackup(plan, context: context, current: current) {
      let saved = try self.folderBackupProfiles(session: context)
      guard saved.revision == revision,
        saved.profiles.contains(where: {
          $0.id == profile.id && $0.automaticUploadID == profile.automaticUploadID && !$0.paused
            && $0.allowsAutomaticFolderCreation == profile.allowsAutomaticFolderCreation
        })
      else { throw FolderBackupProfileError.changed }
    }
  }

  func runAutomaticCameraBackup(
    _ review: PhotoBackupReview, setup: PhotoBackupSetup, target: ScheduledPhotoBackupCheck,
    context: AccountSearchContext, current: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> Int {
    let account = try folderBackupsAccount(context)
    guard current(), target.automaticUploadID != nil, review.access == .full,
      review.accountID == account.id, FileVersionsContext.sameURL(review.server, account.server),
      FileVersionsContext.sameSpace(review.space, target.space),
      FileVersionsContext.sameURL(review.destination, target.folder),
      review.initialBackup == setup.initialBackup
    else { throw FolderBackupProfileError.changed }
    let items = review.candidates.map {
      AutomaticBackupItem(
        source: .photo($0, access: review.access), original: $0.destination,
        identity: ["camera", $0.assetIdentifier, $0.resource.kind.rawValue],
        revision: [AutomaticBackupItem.stamp($0.created), AutomaticBackupItem.stamp($0.modified)])
    }
    let plan = AutomaticBackupPlan(
      space: target.space, base: target.folder, baseID: target.itemID,
      allowFolderCreation: target.allowsAutomaticFolderCreation,
      unmetered: setup.unmeteredOnly, mode: setup.initialBackup, items: items, needsReview: false)
    return try await runAutomaticBackup(plan, context: context, current: current) {
      let disk = try self.syncDisk()
      guard try disk.read(for: account).scheduledPhotoBackup == target,
        try disk.photoBackupSetup(
          for: account, space: target.space, folder: target.folder, itemID: target.itemID) == setup
      else { throw FolderBackupProfileError.changed }
    }
  }

  private func runAutomaticBackup(
    _ plan: AutomaticBackupPlan, context: AccountSearchContext,
    current: @escaping @MainActor @Sendable () -> Bool,
    checkSettings: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> Int {
    let account = try folderBackupsAccount(context)
    let usable: @MainActor @Sendable () throws -> Void = {
      guard current(), !Task.isCancelled, !self.loading, self.library.isAccountAdmitted(account.id),
        self.spaces.contains(where: { FileVersionsContext.sameSpace($0, plan.space) })
      else { throw CancellationError() }
    }
    let authorize: @MainActor @Sendable () throws -> Void = {
      try usable()
      try checkSettings()
      let pairs = try self.syncDisk().syncPairs(for: account).pairs
      guard !pairs.contains(where: { $0.overlaps(space: plan.space, folder: plan.base) })
      else { throw FolderSyncPreview.Failure.overlap }
    }
    try authorize()
    let root = try FileLibraryDisk.root()
    let journal = try AutomaticBackupJournal(library: root, accountID: account.id)
    let client = OpenCloudClient(
      account: account, networkPolicy: plan.unmetered ? .unmeteredOnly : .standard)
    let work = try folderBackupRuns.start {
      var result = FolderBackupSummary()
      var review = plan.needsReview ? AutomaticBackupNeedsReview() : nil
      var remainingFolders = plan.allowFolderCreation ? 8 : 0
      for (index, item) in plan.items.enumerated() {
        if result.uploaded >= 8 { break }
        if index.isMultiple(of: 32) { await Task.yield() }
        try usable()
        let slot = journal.slot(
          server: account.server, spaceID: plan.space.id, baseID: plan.baseID,
          original: item.original, source: item.identity, revision: item.revision)
        do {
          guard try journal.needsUpload(slot) else { continue }
        } catch AutomaticBackupJournal.Failure.changed, AutomaticBackupJournal.Failure.uncertain {
          review = review ?? AutomaticBackupNeedsReview()
          continue
        }
        try authorize()
        let credential = try await self.credential(context.account, refreshOAuth: !plan.unmetered)
        try authorize()
        let parent: (id: String, original: BackupDestinationCheck)
        do {
          guard
            let checked = try await self.automaticParent(
              of: item.original, plan: plan, account: account, client: client,
              credential: credential, journal: journal, remainingFolders: &remainingFolders,
              authorize: authorize)
          else {
            if plan.allowFolderCreation {
              review = review ?? AutomaticBackupNeedsReview(.folderLimit)
              break
            }
            if review?.reason != .folderUnconfirmed {
              review = AutomaticBackupNeedsReview(.folderMissing)
            }
            continue
          }
          parent = checked
        } catch AutomaticBackupJournal.Failure.changed, AutomaticBackupJournal.Failure.uncertain {
          review = AutomaticBackupNeedsReview(.folderUnconfirmed)
          continue
        } catch VerifiedFolderCreationError.outcomeUncertain {
          throw AutomaticBackupNeedsReview(.folderUnconfirmed)
        }
        try authorize()
        if case .occupied(let existing) = parent.original {
          if plan.mode == .missingOnly { continue }
          if plan.mode == .skipIdentical {
            let equal = try await self.compareAutomaticBackup(
              item, existing: existing, plan: plan, account: account, client: client,
              credential: credential, usable: usable)
            if !equal { review = review ?? AutomaticBackupNeedsReview() }
            continue
          }
        }
        let label = item.original.lastPathComponent
        let attempt = try journal.plan(slot, original: label)
        let folder = item.original.deletingLastPathComponent()
        let output = try client.childURL(name: attempt.filename, parent: folder, in: plan.space)
        do {
          try await self.library.scheduledUpload(
            accountID: account.id, name: label, destination: output, space: plan.space
          ) {
            try authorize()
            let staging = try UploadStaging(
              root: root.appendingPathComponent("Uploads", isDirectory: true))
            let lease = Mutex(true)
            return try await withTaskCancellationHandler {
              let prepared = try await UniqueBackupUpload.prepare(
                item.source, account: account, staging: staging,
                maximumBytes: AutomaticBackupLimits.maximumFileBytes,
                current: { lease.withLock { $0 } })
              do {
                try authorize()
                _ = try await UniqueBackupUpload.submit(
                  prepared, name: attempt.filename, account: account, space: plan.space,
                  parent: folder, parentID: parent.id, credential: credential,
                  unmeteredOnly: plan.unmetered,
                  beforePut: {
                    // Staging can outlive a folder replacement or a change
                    // at the original name. This pass may only read.
                    var noCreation = 0
                    guard
                      let live = try await self.automaticParent(
                        of: item.original, plan: plan, account: account, client: client,
                        credential: credential, journal: journal, remainingFolders: &noCreation,
                        authorize: authorize),
                      live.id.utf8.elementsEqual(parent.id.utf8),
                      live.original == parent.original
                    else { throw AutomaticBackupNeedsReview() }
                    try await MainActor.run {
                      try authorize()
                      try journal.reserve(attempt)
                    }
                  }, requireCurrent: { try await usable() })
                try authorize()
                try journal.confirm(attempt)
              } catch {
                try self.library.discardBackupStage(prepared)
                throw error
              }
              try self.library.discardBackupStage(prepared)
              return prepared.file.length
            } onCancel: {
              lease.withLock { $0 = false }
            }
          }
        } catch {
          try usable()
          do {
            _ = try journal.needsUpload(slot)
          } catch AutomaticBackupJournal.Failure.uncertain {
            throw AutomaticBackupNeedsReview()
          }
          throw error
        }
        result.uploaded += 1
      }
      if let review { throw review }
      return result
    }
    let monitor = Task { @MainActor in
      while !Task.isCancelled {
        do {
          try usable()
          try await Task.sleep(for: .milliseconds(250))
        } catch {
          if !Task.isCancelled { work.cancel() }
          return
        }
      }
    }
    defer { monitor.cancel() }
    return try await withTaskCancellationHandler {
      try await work.value.uploaded
    } onCancel: {
      work.cancel()
    }
  }

  /// A successful MKCOL is never permission to upload. Start again at the
  /// saved destination and verify every receipt on the way to the file.
  private func automaticParent(
    of destination: URL, plan: AutomaticBackupPlan, account: CloudAccount,
    client: OpenCloudClient, credential: AccessCredential, journal: AutomaticBackupJournal,
    remainingFolders: inout Int, authorize: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> (id: String, original: BackupDestinationCheck)? {
    let slot: @MainActor @Sendable (URL, String) -> AutomaticBackupJournal.Slot = { url, parent in
      journal.folderSlot(server: account.server, spaceID: plan.space.id, url: url, parentID: parent)
    }
    while true {
      try authorize()
      let nonce = UUID()
      let creation: AutomaticBackupFolderCreation? =
        remainingFolders > 0
        ? AutomaticBackupFolderCreation(
          reserve: { url, parent in
            try await MainActor.run {
              try authorize()
              // Never recreate a missing branch above an earlier attempt.
              var descendant = destination.deletingLastPathComponent()
              while descendant.pathComponents.count > url.pathComponents.count {
                try journal.checkFolder(slot(descendant, parent.id), foundID: nil)
                descendant.deleteLastPathComponent()
              }
              try journal.reserveFolder(slot(url, parent.id), nonce: nonce)
            }
          },
          confirm: { parent, child in
            try await MainActor.run {
              try authorize()
              try journal.confirmFolder(slot(child.url, parent.id), nonce: nonce, childID: child.id)
            }
          }) : nil
      let result = try await client.automaticBackupParent(
        destination: destination, under: plan.base, expectedBaseID: plan.baseID,
        in: plan.space, credential: credential,
        verifyAncestor: { url, parent, childID in
          try await MainActor.run {
            try journal.checkFolder(slot(url, parent.id), foundID: childID)
          }
        }, creation: creation, requireCurrent: { try await authorize() })
      switch result {
      case .missing: return nil
      case .ready(let id, let original): return (id, original)
      case .created:
        guard remainingFolders > 0 else { throw AutomaticBackupNeedsReview() }
        remainingFolders -= 1
      }
    }
  }

  private func compareAutomaticBackup(
    _ item: AutomaticBackupItem, existing: CloudItem, plan: AutomaticBackupPlan,
    account: CloudAccount,
    client: OpenCloudClient, credential: AccessCredential,
    usable: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> Bool {
    let lease = Mutex(true)
    return try await withTaskCancellationHandler {
      try await client.backupContentsMatch(
        item: existing, under: plan.base, expectedBaseID: plan.baseID, in: plan.space,
        credential: credential, requireCurrent: { try await usable() }
      ) { length in
        try await self.library.backupSourceDigest(
          accountID: account.id,
          stage: { staging in
            switch item.source {
            case .file(let file, let grant):
              return try await staging.importBackupFile(file, from: grant, account: account)
            case .photo(let candidate, let access):
              return try await PhotoBackupOriginalReader().stage(
                candidate, expectedAccess: access, accountID: account.id, in: staging,
                maximumBytes: AutomaticBackupLimits.maximumFileBytes,
                current: { lease.withLock { $0 } })
            }
          }, expectedLength: length, requireCurrent: { try await usable() })
      }
    } onCancel: {
      lease.withLock { $0 = false }
    }
  }
}
