import Foundation
import RaiunCore
import UIKit

enum VersionRestoreAdmissionError: Error {
  case pendingLocalWork
}

@MainActor
final class FileVersionRestoreConfirmation: Identifiable {
  let id = UUID()
  let recordNumber: Int
  let version: RemoteFileVersion
  let listing: FileVersionListing
  let context: FileVersionsContext
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  let connectionRevision: UUID
  let signInRevision: UUID
  private var consumed = false

  init(
    recordNumber: Int, version: RemoteFileVersion, listing: FileVersionListing,
    context: FileVersionsContext, scene: AppLockSceneState.ID, sceneRevision: UUID,
    admission: AppLockController.Admission, connectionRevision: UUID, signInRevision: UUID
  ) {
    self.recordNumber = recordNumber
    self.version = version
    self.listing = listing
    self.context = context
    self.scene = scene
    self.sceneRevision = sceneRevision
    self.admission = admission
    self.connectionRevision = connectionRevision
    self.signInRevision = signInRevision
  }

  func consume() throws {
    guard !consumed else { throw FileVersionRestoreError.staleTarget }
    consumed = true
  }
}

extension AppStore {
  func offersVersionRestore(_ version: RemoteFileVersion, context: FileVersionsContext) -> Bool {
    // This upload is not supported by the alternate browsing transports.
    guard !isUITest, browsingWiFiRoute == nil, browsingCertificate == nil,
      !browsingDisallowsCellular
    else { return false }
    return FileVersionRestoreClient.isEligible(
      version, item: context.item, space: context.space,
      account: makeClient(context.session.account).account)
  }

  func reviewVersionRestore(
    _ version: RemoteFileVersion, number: Int, listing: FileVersionListing,
    context: FileVersionsContext, scene: AppLockSceneState.ID
  ) throws -> FileVersionRestoreConfirmation {
    try Task.checkCancellation()
    guard fileVersionsContextIsCurrent(context), offersVersionRestore(version, context: context),
      context.accepts(listing), number > 0, number <= listing.versions.count,
      FileVersionPreviewSelection.sameVersion(listing.versions[number - 1], version),
      let revision = appLock.activeSceneRevision(scene)
    else { throw FileVersionRestoreError.staleTarget }
    let admission = try appLock.captureAdmission()
    try requireVersionRestoreLocalWorkClear(context)
    return FileVersionRestoreConfirmation(
      recordNumber: number, version: version, listing: listing, context: context,
      scene: scene, sceneRevision: revision, admission: admission,
      connectionRevision: browsingConnectionRevision, signInRevision: browserSignInRevision)
  }

  func restoreVersion(
    _ review: FileVersionRestoreConfirmation,
    current: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> FileVersionRestoreResult {
    try review.consume()
    let checked: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard current(), self.fileVersionsContextIsCurrent(review.context),
        self.appLock.accepts(review.admission),
        self.appLock.activeSceneRevision(review.scene) == review.sceneRevision,
        self.browsingConnectionRevision == review.connectionRevision,
        self.browserSignInRevision == review.signInRevision,
        UIApplication.shared.applicationState == .active,
        UIApplication.shared.isProtectedDataAvailable
      else { throw FileVersionRestoreError.staleTarget }
    }
    try checked()
    let account = review.context.session.account
    let context = review.context
    let authorization = try await credential(account)
    try checked()
    let client = FileVersionRestoreClient(account: makeClient(account).account)
    let version = review.version
    let listing = review.listing
    return try await networkMutation {
      try await client.replace(
        with: version, from: listing, credential: authorization,
        beforeWrite: { try await self.requireVersionRestoreLocalWorkClear(context) },
        requireCurrent: { try await checked() })
    } onRetired: { _ in
      FileVersionRestoreError.outcomeUncertain
    }
  }

  /// A saved draft never grants write authority, and restore must not consume it.
  private func requireVersionRestoreLocalWorkClear(_ context: FileVersionsContext) throws {
    let account = context.session.account
    let space = context.space
    let item = context.item
    guard !library.pendingLocalRecoveryAccounts.contains(account.id),
      !library.transfers.contains(where: { transfer in
        transfer.accountID.utf8.elementsEqual(account.id.utf8)
          && FileVersionsContext.sameSpace(transfer.space, space)
          && FileVersionsContext.sameURL(transfer.item.url, item.url)
          && transfer.transferDirection == .upload
          && (transfer.status.isActive || transfer.status == .interrupted)
      })
    else { throw VersionRestoreAdmissionError.pendingLocalWork }

    let cloud = makeClient(account).account
    let drafts = try TextDraftStore(library: FileLibraryDisk.root())
    let scope = try TextDraftScope(account: cloud, space: space, item: item)
    guard try drafts.load(scope) == nil else {
      throw VersionRestoreAdmissionError.pendingLocalWork
    }
    if item.url.pathExtension.lowercased() == "ocnote" {
      let scope = try CloudNoteDraftScope(account: cloud, space: space, item: item)
      guard try drafts.loadCloudNote(scope) == nil else {
        throw VersionRestoreAdmissionError.pendingLocalWork
      }
    }
  }
}
