import Foundation
import RaiunCore

/// Each check belongs to the current account, destination and reviewed run.
/// The upload path independently verifies the folder and uses create-only PUT.
struct BackupFileCheck: Sendable {
  let mode: InitialBackup
  let client: OpenCloudClient
  let accountID: String
  let space: CloudSpace
  let base: URL
  let baseID: String
  let credential: AccessCredential
  let requireCurrent: @Sendable () async throws -> Void

  enum Outcome: Sendable { case upload, occupied, identical, conflict }

  @MainActor
  func inspect(
    _ destination: URL, library: FileLibrary,
    stage: @escaping @Sendable (UploadStaging) async throws -> StagedUploadFile
  ) async throws -> Outcome {
    guard mode == .missingOnly || mode == .skipIdentical else { return .upload }
    try await requireCurrent()
    let state = try await client.backupDestinationCheck(
      destination: destination, under: base, expectedBaseID: baseID, in: space,
      credential: credential, requireCurrent: requireCurrent)
    try await requireCurrent()
    guard case .occupied(let item) = state else { return .upload }
    if mode == .missingOnly { return .occupied }
    guard !item.isFolder, let size = item.size,
      FolderSyncDecision.Remote(resourceID: item.id, etag: item.etag, size: size) != nil
    else { return .conflict }
    let equal = try await client.backupContentsMatch(
      item: item, under: base, expectedBaseID: baseID, in: space,
      credential: credential, requireCurrent: requireCurrent
    ) { length in
      try await requireCurrent()
      return try await library.backupSourceDigest(
        accountID: accountID, stage: stage, expectedLength: length, requireCurrent: requireCurrent)
    }
    try await requireCurrent()
    return equal ? .identical : .conflict
  }
}

extension FolderBackupSummary {
  @MainActor
  mutating func shouldUpload(
    _ outcome: BackupFileCheck.Outcome, name: String, conflicts: BackupConflictDecision
  ) async throws -> Bool {
    try Task.checkCancellation()
    switch outcome {
    case .upload: return true
    case .identical: identical += 1
    case .occupied: alreadyPresent += 1
    case .conflict:
      try await conflicts.askToSkip(name)
      alreadyPresent += 1
    }
    return false
  }
}
