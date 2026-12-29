import Foundation
import RaiunCore
import UIKit

struct OrdinaryFolderDestination: Identifiable, Sendable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let folder: URL
  let folderName: String
  let folderItemID: String
}

@MainActor
struct PickerUploadReview {
  let originalName: String
  let alternateName: String?
  fileprivate let copyID: UUID
  fileprivate let destination: UploadDestination
  fileprivate let isCurrent: @MainActor @Sendable () -> Bool
  fileprivate let connection: ForegroundFileChangeConnection?

  static func suggestedName(afterConflictWith name: String) -> String? {
    let path = name as NSString
    let suffix = path.pathExtension
    let alternate =
      suffix.isEmpty
      ? name + " (1)" : path.deletingPathExtension + " (1)." + suffix
    return alternate.utf8.count <= 255 ? alternate : nil
  }

  fileprivate func reviewedName(keepBoth: Bool) throws -> String {
    if keepBoth, let alternateName { return alternateName }
    if !keepBoth, alternateName == nil { return originalName }
    throw UploadAdmissionError.destinationChanged
  }
}

extension AppStore {
  func reviewPickerUpload(
    _ copy: UploadPickerCopy, name: String, destination: UploadDestination,
    ownerScene: AppLockSceneState.ID?
  ) async throws -> PickerUploadReview {
    let admission = try appLock.captureAdmission()
    guard let ownerScene, let revision = appLock.activeSceneRevision(ownerScene),
      let folder = destination.folder, let folderID = destination.folderItemID
    else { throw UploadAdmissionError.destinationChanged }
    let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self else { return false }
      return self.appLock.accepts(admission)
        && !self.pairedConnectionBlocksFileChanges
        && self.appLock.activeSceneRevision(ownerScene) == revision
        && self.pickerUploadDestinationIsCurrent(destination)
    }
    guard !pairedConnectionBlocksFileChanges else {
      throw WiFiRouteNetwork.SetupError.pairedWritesUnavailable
    }
    guard isCurrent() else { throw UploadAdmissionError.destinationChanged }
    try UploadPickerCopies.shared.requireUnchanged(copy, accountID: destination.account.id)
    let client = makeClient(destination.account)
    let connection = try await foregroundFileChangeConnection(
      destination.account, admission: admission, isCurrent: isCurrent)
    let occupied = try await checkPickerName(
      name, copy: copy, client: client, destination: destination, folder: folder,
      folderID: folderID, connection: connection, isCurrent: isCurrent)
    try UploadPickerCopies.shared.requireUnchanged(copy, accountID: destination.account.id)
    var alternateName: String?
    if occupied {
      guard let alternate = PickerUploadReview.suggestedName(afterConflictWith: name),
        (try? client.childURL(name: alternate, parent: folder, in: destination.space)) != nil
      else { throw UploadAdmissionError.alternateUnavailable }
      alternateName = alternate
    }
    return PickerUploadReview(
      originalName: name, alternateName: alternateName, copyID: copy.id,
      destination: destination, isCurrent: isCurrent, connection: connection)
  }

  func upload(
    _ copy: UploadPickerCopy, review: PickerUploadReview, keepBoth: Bool,
    onQueued: @MainActor () -> Void
  ) async throws {
    let destination = review.destination
    guard !Task.isCancelled, review.isCurrent(), review.copyID == copy.id,
      let folder = destination.folder, let folderID = destination.folderItemID
    else { throw UploadAdmissionError.destinationChanged }
    let account = destination.account
    let name = try review.reviewedName(keepBoth: keepBoth)
    let copies = UploadPickerCopies.shared
    try copies.requireUnchanged(copy, accountID: account.id)
    let client = makeClient(account)
    try await review.connection?.requireCurrent()
    if keepBoth {
      let occupied = try await checkPickerName(
        name, copy: copy, client: client, destination: destination, folder: folder,
        folderID: folderID, connection: review.connection, isCurrent: review.isCurrent)
      guard !occupied else { throw FileUploadError.destinationOccupied }
      try copies.requireUnchanged(copy, accountID: account.id)
    }
    let url = try client.childURL(name: name, parent: folder, in: destination.space)
    let transfer = try review.connection?.transport(.upload, target: url, in: destination.space)
    let uploadClient =
      transfer.map { OpenCloudClient(account: client.account, transport: $0) }
      ?? client
    let upload = transfer.map { FileUploader(transport: $0, preflight: $0) }
    let identifier = library.upload(
      source: copy.url, name: name, destination: url, space: destination.space, account: account,
      manualUploadIsCurrent: review.isCurrent, using: upload,
      credential: { [weak self, isCurrent = review.isCurrent] in
        guard let self, isCurrent() else { throw CancellationError() }
        let authorization = try await self.credential(account)
        guard isCurrent() else { throw CancellationError() }
        try await self.network {
          guard await isCurrent() else { throw CancellationError() }
          try await uploadClient.checkOrdinaryUploadFolder(
            folder, expectedID: folderID, in: destination.space, credential: authorization)
        }
        guard isCurrent() else { throw CancellationError() }
        return authorization
      },
      validatePickerSource: {
        try copies.requireUnchanged(copy, accountID: account.id)
      },
      sourceFinished: { try copies.release(copy) })
    guard identifier != nil else { throw UploadAdmissionError.notQueued }
    onQueued()
  }

  private func checkPickerName(
    _ name: String, copy: UploadPickerCopy, client: OpenCloudClient,
    destination: UploadDestination, folder: URL, folderID: String,
    connection: ForegroundFileChangeConnection?,
    isCurrent: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> Bool {
    let url = try client.childURL(name: name, parent: folder, in: destination.space)
    let preflight = try connection?.transport(.upload, target: url, in: destination.space)
    let preflightClient =
      preflight.map { OpenCloudClient(account: client.account, transport: $0) }
      ?? client
    let authorization = try await credential(destination.account)
    guard isCurrent() else { throw CancellationError() }
    let request = try client.uploadRequest(
      to: url, in: destination.space, length: copy.size, contentType: "application/octet-stream",
      condition: .createOnly, credential: authorization)
    let occupied = try await network { [library] in
      guard await isCurrent() else { throw CancellationError() }
      try await preflightClient.checkOrdinaryUploadFolder(
        folder, expectedID: folderID, in: destination.space, credential: authorization)
      guard await isCurrent() else { throw CancellationError() }
      if let preflight {
        return try await FileUploader(transport: preflight, preflight: preflight)
          .createDestinationIsOccupied(request)
      }
      return try await library.pickerUploadDestinationIsOccupied(request)
    }
    try Task.checkCancellation()
    guard isCurrent() else { throw CancellationError() }
    return occupied
  }

  func pickerUploadDestinationIsCurrent(_ destination: UploadDestination) -> Bool {
    let account = destination.account
    let space = destination.space
    guard let folder = destination.folder, let folderID = destination.folderItemID,
      !folderID.isEmpty, let selectedAccount, let selectedSpace, let currentFolder = self.folder
    else { return false }
    return UIApplication.shared.applicationState == .active
      && UIApplication.shared.isProtectedDataAvailable && contentIsReady
      && contextGeneration == destination.generation
      && !isUITest && !loading && !recoveryRequired && !recoveryInProgress
      && accounts.contains(account) && selectedAccount == account
      && selectedAccount.id.utf8.elementsEqual(account.id.utf8)
      && FileVersionsContext.sameURL(selectedAccount.server, account.server)
      && selectedSpace == space && FileVersionsContext.sameSpace(selectedSpace, space)
      && spaces.contains(where: { $0 == space && FileVersionsContext.sameSpace($0, space) })
      && FileVersionsContext.sameURL(currentFolder, folder)
      && breadcrumbs.last?.itemID.utf8.elementsEqual(folderID.utf8) == true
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
    _ scan: EncodedScan, name: String, destination: OrdinaryFolderDestination,
    choice: ChosenScanDestination? = nil
  ) throws -> String {
    guard scanDestinationIsCurrent(destination, choice: choice) else {
      throw UploadAdmissionError.destinationChanged
    }
    guard name.utf8.count <= 255, name.hasSuffix("." + scan.format.fileExtension) else {
      throw CloudError.invalidName
    }
    let account = destination.session.account
    let client = makeClient(account)
    let url = try client.childURL(name: name, parent: destination.folder, in: destination.space)
    let workflow = try workflowScanUpload(choice, destination: destination, name: name)
    let identifier = library.upload(
      generated: scan.data, maximumBytes: Int64(ScanEncoder.maximumOutputBytes),
      contentType: scan.format.mimeType, name: name,
      destination: url, space: destination.space, account: account,
      beforeSubmit: scanDestinationBeforeSubmit(destination, choice: choice),
      workflowScan: workflow,
      credential: { [weak self] in
        guard let self, self.scanDestinationIsCurrent(destination, choice: choice) else {
          throw CancellationError()
        }
        if let choice {
          return try await self.scanDestinationCredential(for: choice, client: client)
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

enum UploadAdmissionError: LocalizedError {
  case destinationChanged
  case notQueued
  case alternateUnavailable

  var errorDescription: String? {
    switch self {
    case .destinationChanged:
      String(localized: "This folder changed. Close Upload and choose the destination again.")
    case .alternateUnavailable:
      String(localized: "A file with this name already exists. Enter a shorter name or cancel.")
    case .notQueued:
      String(
        localized: "The upload could not start. Check available storage and unlock your device.")
    }
  }
}
