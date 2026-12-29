import Combine
import Foundation
import RaiunCore

extension AppStore {
  // Received-share endpoints do not belong to the verified ordinary browsing route.
  var receivedShareTransfersAreAvailable: Bool {
    browsingWiFiRoute == nil && browsingCertificate == nil
  }

  func prepareDirectReceivedFile(
    _ share: ReceivedShare, context: AccountSearchContext,
    scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> ReceivedShareTransferFile {
    try await withReceivedShareClient(
      context, in: scene, sceneRevision: revision, transferOnly: true
    ) {
      client, credential, requireCurrent in
      try await client.prepareDirectFile(
        share, credential: credential, requireCurrent: requireCurrent)
    }
  }

  func readReceivedShareCopy(
    _ file: ReceivedShareTransferFile, share: ReceivedShare, context: AccountSearchContext,
    scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> Data {
    try await withReceivedShareClient(
      context, in: scene, sceneRevision: revision, transferOnly: true
    ) {
      client, credential, requireCurrent in
      try await client.readFileCopy(
        file, in: share, credential: credential, requireCurrent: requireCurrent)
    }
  }

  func uploadReceivedShareCopy(
    _ source: UploadPickerCopy, nonce: UUID, to folder: ReceivedShareUploadFolder,
    share: ReceivedShare, context: AccountSearchContext,
    scene: AppLockSceneState.ID, revision: UUID
  ) async throws {
    let accountID = context.account.id
    let checkSource: @Sendable () async throws -> Void = {
      try await UploadPickerCopies.shared.requireUnchanged(source, accountID: accountID)
    }
    try await checkSource()
    try await withReceivedShareClient(
      context, in: scene, sceneRevision: revision, transferOnly: true
    ) {
      client, credential, requireCurrent in
      try await client.uploadCopy(
        from: source.url, filename: source.url.lastPathComponent, nonce: nonce, length: source.size,
        to: folder, in: share, credential: credential, verifySource: checkSource,
        requireCurrent: requireCurrent)
    }
  }

  func saveReceivedShareCopy(
    _ file: ReceivedShareTransferFile, share: ReceivedShare, context: AccountSearchContext,
    scene: AppLockSceneState.ID, revision: UUID, in folder: URL
  ) async throws {
    let routeRevision = browsingConnectionRevision
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard self.receivedSharesAreCurrent(context, in: scene),
        self.receivedShareTransfersAreAvailable, self.browsingConnectionRevision == routeRevision,
        self.appLock.activeSceneRevision(scene) == revision
      else { throw CancellationError() }
    }
    try check()
    let capture = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      return try OCNoteExport.OrdinaryDestination(folder: folder)
    }
    let target = try await withTaskCancellationHandler {
      try await capture.value
    } onCancel: {
      capture.cancel()
    }
    try check()
    let bytes = try await readReceivedShareCopy(
      file, share: share, context: context, scene: scene, revision: revision)
    try check()
    let lease = BulkFilesCopyLease()
    let accountObserver = objectWillChange.sink { _ in lease.revoke() }
    let lockObserver = appLock.objectWillChange.sink { _ in lease.revoke() }
    defer {
      accountObserver.cancel()
      lockObserver.cancel()
      lease.revoke()
    }
    try await networkMutation(
      {
        try await check()
        let worker = Task.detached(priority: .userInitiated) {
          try target.save(bytes, name: file.name, requireCurrent: lease.requireCurrent)
        }
        try await withTaskCancellationHandler {
          try await worker.value
        } onCancel: {
          lease.revoke()
          worker.cancel()
        }
      }, onRetired: { _ in OCNoteExportError.publishUncertain })
    do {
      try check()
      try lease.requireCurrent()
    } catch {
      throw OCNoteExportError.publishUncertain
    }
  }
}
