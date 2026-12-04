import Foundation
import RaiunCore

struct ScanDestination: Identifiable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  let folder: URL
  let folderName: String
}

extension AppStore {
  func upload(
    source: URL, name: String, destination: UploadDestination,
    sourceFinished: @escaping @MainActor () throws -> Void
  ) throws {
    guard !isUITest, !loading, !recoveryRequired, !recoveryInProgress,
      accounts.contains(destination.account), selectedAccount == destination.account,
      spaces.contains(destination.space), selectedSpace == destination.space,
      folder == destination.folder
    else { throw UploadAdmissionError.destinationChanged }
    let client = makeClient(destination.account)
    let url = try client.childURL(
      name: name, parent: destination.folder ?? destination.space.davRoot,
      in: destination.space)
    let account = destination.account
    let identifier = library.upload(
      source: source, name: name, destination: url, space: destination.space, account: account,
      credential: { [weak self] in
        guard let self, !self.recoveryRequired, !self.recoveryInProgress,
          self.accounts.contains(account), self.selectedAccount == account
        else { throw CancellationError() }
        return try await self.credential(account)
      },
      sourceFinished: sourceFinished)
    guard identifier != nil else { throw UploadAdmissionError.notQueued }
  }

  func scanDestination() -> ScanDestination? {
    guard !isUITest, let session = searchContext(), let space = selectedSpace,
      spaces.contains(space), let folder, let breadcrumb = breadcrumbs.last,
      breadcrumb.url.absoluteString.utf8.elementsEqual(folder.absoluteString.utf8)
    else { return nil }
    return ScanDestination(
      session: session, space: space, folder: folder, folderName: breadcrumb.name)
  }

  func scanDestinationIsCurrent(_ destination: ScanDestination) -> Bool {
    !isUITest && !loading && searchContextIsCurrent(destination.session)
      && selectedSpace == destination.space && spaces.contains(destination.space)
      && folder?.absoluteString.utf8.elementsEqual(destination.folder.absoluteString.utf8) == true
  }

  func uploadScan(
    _ scan: EncodedScan, name: String, destination: ScanDestination
  ) throws {
    guard scanDestinationIsCurrent(destination) else {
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
        guard let self, self.scanDestinationIsCurrent(destination) else {
          throw CancellationError()
        }
        let authorization = try await self.credential(account)
        guard self.scanDestinationIsCurrent(destination) else { throw CancellationError() }
        try await client.checkOrdinaryUploadFolder(
          destination.folder, in: destination.space, credential: authorization)
        guard self.scanDestinationIsCurrent(destination) else { throw CancellationError() }
        return authorization
      })
    guard identifier != nil else { throw UploadAdmissionError.notQueued }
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
