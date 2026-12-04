import Foundation
import RaiunCore
import UIKit

struct OrdinaryFolderDestination: Identifiable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let folder: URL
  let folderName: String
  let folderItemID: String
}

extension AppStore {
  func upload(
    source: URL, name: String, destination: UploadDestination,
    ownerScene: AppLockSceneState.ID? = nil,
    sourceFinished: @escaping @MainActor () throws -> Void
  ) throws {
    let admission = try appLock.captureAdmission()
    guard let ownerScene else { throw UploadAdmissionError.destinationChanged }
    let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self else { return false }
      return UIApplication.shared.applicationState == .active
        && UIApplication.shared.isProtectedDataAvailable
        && self.appLock.sceneIsActive(ownerScene)
        && self.appLock.accepts(admission) && self.contextGeneration == destination.generation
        && !self.isUITest && !self.loading && !self.recoveryRequired && !self.recoveryInProgress
        && self.accounts.contains(destination.account)
        && self.selectedAccount == destination.account
        && self.spaces.contains(destination.space) && self.selectedSpace == destination.space
        && self.folder == destination.folder
    }
    guard isCurrent() else { throw UploadAdmissionError.destinationChanged }
    let client = makeClient(destination.account)
    let url = try client.childURL(
      name: name, parent: destination.folder ?? destination.space.davRoot,
      in: destination.space)
    let account = destination.account
    let identifier = library.upload(
      source: source, name: name, destination: url, space: destination.space, account: account,
      manualUploadIsCurrent: isCurrent,
      credential: { [weak self] in
        guard let self, isCurrent() else { throw CancellationError() }
        let credential = try await self.credential(account)
        try self.appLock.require(admission)
        guard isCurrent() else { throw CancellationError() }
        return credential
      },
      sourceFinished: sourceFinished)
    guard identifier != nil else { throw UploadAdmissionError.notQueued }
  }

  func folderDestination() -> OrdinaryFolderDestination? {
    guard !isUITest, let session = searchContext(), let space = selectedSpace,
      spaces.contains(space), let folder, let breadcrumb = breadcrumbs.last,
      breadcrumb.url.absoluteString.utf8.elementsEqual(folder.absoluteString.utf8)
    else { return nil }
    return OrdinaryFolderDestination(
      session: session, space: space, folder: folder, folderName: breadcrumb.name,
      folderItemID: breadcrumb.itemID)
  }

  func folderDestinationIsCurrent(_ destination: OrdinaryFolderDestination) -> Bool {
    let account = destination.session.account
    let space = destination.space
    return !isUITest && !loading && searchContextIsCurrent(destination.session)
      && selectedAccount?.id.utf8.elementsEqual(account.id.utf8) == true
      && selectedAccount.map({ FileVersionsContext.sameURL($0.server, account.server) }) == true
      && selectedSpace.map({ $0 == space && FileVersionsContext.sameSpace($0, space) }) == true
      && spaces.contains(where: { $0 == space && FileVersionsContext.sameSpace($0, space) })
      && folder?.absoluteString.utf8.elementsEqual(destination.folder.absoluteString.utf8) == true
      && breadcrumbs.last?.itemID.utf8.elementsEqual(destination.folderItemID.utf8) == true
  }

  /// Returns the queued transfer identifier. Creation is confirmed by the transfer history.
  @discardableResult
  func uploadScan(
    _ scan: EncodedScan, name: String, destination: OrdinaryFolderDestination
  ) throws -> String {
    guard folderDestinationIsCurrent(destination) else {
      throw UploadAdmissionError.destinationChanged
    }
    guard name.utf8.count <= 255, name.hasSuffix("." + scan.format.fileExtension) else {
      throw CloudError.invalidName
    }
    let account = destination.session.account
    let client = makeClient(account)
    let url = try client.childURL(name: name, parent: destination.folder, in: destination.space)
    let identifier = library.upload(
      generated: scan.data, maximumBytes: Int64(ScanEncoder.maximumOutputBytes),
      contentType: scan.format.mimeType, name: name,
      destination: url, space: destination.space, account: account,
      credential: { [weak self] in
        guard let self, self.folderDestinationIsCurrent(destination) else {
          throw CancellationError()
        }
        let authorization = try await self.credential(account)
        guard self.folderDestinationIsCurrent(destination) else { throw CancellationError() }
        try await client.checkOrdinaryUploadFolder(
          destination.folder, expectedID: destination.folderItemID, in: destination.space,
          credential: authorization)
        guard self.folderDestinationIsCurrent(destination) else { throw CancellationError() }
        return authorization
      })
    guard let identifier else { throw UploadAdmissionError.notQueued }
    return identifier
  }

  func uploadIncomingShare(
    _ item: ShareHandoffMetadata, from inbox: ShareHandoffStore,
    destination: OrdinaryFolderDestination
  ) throws {
    guard folderDestinationIsCurrent(destination) else {
      throw UploadAdmissionError.destinationChanged
    }
    let account = destination.session.account
    let client = makeClient(account)
    let (folder, space) = (destination.folder, destination.space)
    let url = try client.childURL(
      name: item.filename, parent: folder, in: space)
    let queued = library.uploadIncomingShare(
      item, from: inbox, account: account, destination: url, space: space,
      credential: { [weak self] in
        guard let self, self.folderDestinationIsCurrent(destination) else {
          throw CancellationError()
        }
        let authorization = try await self.credential(account)
        guard self.folderDestinationIsCurrent(destination) else { throw CancellationError() }
        try await self.network {
          try await client.checkOrdinaryUploadFolder(folder, in: space, credential: authorization)
        }
        guard self.folderDestinationIsCurrent(destination) else { throw CancellationError() }
        return authorization
      })
    guard queued != nil else { throw UploadAdmissionError.notQueued }
  }
}

private enum UploadAdmissionError: LocalizedError {
  case destinationChanged, notQueued

  var errorDescription: String? {
    switch self {
    case .destinationChanged: "This folder changed. Close Upload and choose the destination again."
    case .notQueued: "The upload could not start. Check available storage and unlock your device."
    }
  }
}
