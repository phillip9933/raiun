import Foundation
import RaiunCore

enum UniqueBackupUpload {
  enum Source: Sendable {
    case file(FolderBackupFile, grant: FolderBackupSource)
    case photo(PhotoBackupReview.Candidate, access: PhotoBackupAccess)
  }

  struct Prepared: Sendable {
    let fingerprint: FolderSyncDecision.Local
    fileprivate let account: CloudAccount
    fileprivate let source: Source
    fileprivate let stage: StagedUploadFile
    fileprivate let staging: UploadStaging
    fileprivate let maximumBytes: Int64
    fileprivate let isCurrent: @Sendable () -> Bool

    var file: StagedUploadFile { stage }

    func discard() throws { try staging.discard(stage) }
  }

  static func prepare(
    _ source: Source, account: CloudAccount, staging: UploadStaging, maximumBytes: Int64,
    current: @escaping @Sendable () -> Bool
  ) async throws -> Prepared {
    guard maximumBytes > 0 else { throw UploadStagingError.sizeLimit }
    let stage = try await stageSource(
      source, account: account, staging: staging, maximumBytes: maximumBytes, current: current)
    do {
      let digest = try await OpenCloudClient.backupStageDigest(stage.url, length: stage.length) {
        try require(current)
      }
      guard let fingerprint = FolderSyncDecision.Local(sha256: digest, size: stage.length) else {
        throw UploadStagingError.sourceChanged
      }
      return Prepared(
        fingerprint: fingerprint, account: account, source: source, stage: stage, staging: staging,
        maximumBytes: maximumBytes, isCurrent: current)
    } catch {
      try staging.discard(stage)
      throw error
    }
  }

  static func submit(
    _ prepared: Prepared, name: String, account: CloudAccount,
    space: CloudSpace, parent: URL, parentID: String, credential: AccessCredential,
    unmeteredOnly: Bool, beforePut: @escaping @Sendable () async throws -> Void,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncDecision.Remote {
    guard account.id.utf8.elementsEqual(prepared.account.id.utf8),
      account.server.absoluteString.utf8.elementsEqual(prepared.account.server.absoluteString.utf8)
    else { throw FolderBackupSourceError.wrongAccount }
    let admit: @Sendable () async throws -> Void = {
      try require(prepared.isCurrent)
      try await requireCurrent()
      try require(prepared.isCurrent)
    }
    let client = OpenCloudClient(
      account: account, networkPolicy: unmeteredOnly ? .unmeteredOnly : .standard)
    return try await client.uniqueBackupUpload(
      name: name, staged: prepared.stage, fingerprint: prepared.fingerprint, space: space,
      parent: parent, parentID: parentID, credential: credential,
      verifySource: { try await verifySource(prepared, requireCurrent: admit) },
      beforePut: beforePut, requireCurrent: admit)
  }

  private static func verifySource(
    _ prepared: Prepared, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await requireCurrent()
    let proof = try await stageSource(
      prepared.source, account: prepared.account, staging: prepared.staging,
      maximumBytes: prepared.maximumBytes, current: prepared.isCurrent)
    do {
      guard proof.length == prepared.fingerprint.size,
        try await OpenCloudClient.backupStageDigest(
          proof.url, length: proof.length, requireCurrent: requireCurrent)
          == prepared.fingerprint.sha256
      else { throw UploadStagingError.sourceChanged }
    } catch {
      try prepared.staging.discard(proof)
      throw error
    }
    try prepared.staging.discard(proof)
  }

  private static func stageSource(
    _ source: Source, account: CloudAccount, staging: UploadStaging, maximumBytes: Int64,
    current: @escaping @Sendable () -> Bool
  ) async throws -> StagedUploadFile {
    try require(current)
    switch source {
    case .file(let file, let grant):
      guard (0...maximumBytes).contains(file.size) else { throw UploadStagingError.sizeLimit }
      return try await staging.importBackupFile(file, from: grant, account: account) {
        try require(current)
      }
    case .photo(let candidate, let access):
      guard access == .full else { throw PhotoBackupResourceReadError.permissionChanged }
      return try await PhotoBackupOriginalReader().stage(
        candidate, expectedAccess: access, accountID: account.id, in: staging,
        maximumBytes: maximumBytes,
        current: { (try? PhotoBackupOriginalReader.require(access, current: current)) != nil })
    }
  }

  private static func require(_ current: @Sendable () -> Bool) throws {
    try Task.checkCancellation()
    guard current() else { throw CancellationError() }
  }
}
