import Foundation
import RaiunCore
import Synchronization

private final class PhotoBackupRunLease: Sendable {
  private let open = Mutex(true)
  var isOpen: Bool { open.withLock { $0 } }
  func revoke() { open.withLock { $0 = false } }
}

extension AppStore {
  func photoBackupSetup(for destination: OrdinaryFolderDestination) throws -> PhotoBackupSetup? {
    guard folderDestinationIsCurrent(destination) else { throw FolderBackupProfileError.changed }
    let account = try folderBackupsAccount(destination.session)
    return try FolderBackupProfileStore(library: FileLibraryDisk.root()).photoBackupSetup(
      for: account, space: destination.space, folder: destination.folder,
      itemID: destination.folderItemID)
  }

  func setPhotoBackupSetup(_ setup: PhotoBackupSetup?, for destination: OrdinaryFolderDestination)
    throws
  {
    guard folderDestinationIsCurrent(destination), !folderBackupRuns.running else {
      throw FolderBackupProfileError.changed
    }
    let account = try folderBackupsAccount(destination.session)
    try FolderBackupProfileStore(library: FileLibraryDisk.root()).setPhotoBackupSetup(
      setup, for: account, space: destination.space, folder: destination.folder,
      itemID: destination.folderItemID)
  }

  func startPhotoBackup(
    _ review: PhotoBackupReview, destination: OrdinaryFolderDestination
  ) throws -> Task<FolderBackupSummary, Error> {
    let lease = PhotoBackupRunLease()
    try requirePhotoBackup(review, destination: destination, lease: lease)
    return try folderBackupRuns.start(
      revoke: { lease.revoke() },
      {
        try await self.runPhotoBackup(review, destination: destination, lease: lease)
      })
  }

  private func runPhotoBackup(
    _ review: PhotoBackupReview, destination: OrdinaryFolderDestination, lease: PhotoBackupRunLease
  ) async throws -> FolderBackupSummary {
    try requirePhotoBackup(review, destination: destination, lease: lease)
    let saved = destination.session.account
    let client = makeClient(saved)
    let space = destination.space
    let base = destination.folder
    let authorization = try await credential(saved)
    try requirePhotoBackup(review, destination: destination, lease: lease)
    let live = try await network { try await client.listSpaces(credential: authorization) }
    guard live.contains(where: { FileVersionsContext.sameSpace($0, space) }) else {
      throw FolderBackupRunError.destinationChanged
    }
    var summary = FolderBackupSummary()
    for candidate in review.candidates {
      try requirePhotoBackup(review, destination: destination, lease: lease)
      let parent = candidate.destination.deletingLastPathComponent()
      guard
        let id = library.uploadPhotoBackup(
          candidate, access: review.access, account: saved, space: space,
          current: { lease.isOpen },
          credential: { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requirePhotoBackup(review, destination: destination, lease: lease)
            let access = try await self.credential(saved)
            try self.requirePhotoBackup(review, destination: destination, lease: lease)
            try await self.network {
              try await client.prepareBackupUploadFolder(
                parent, under: base, expectedBaseID: destination.folderItemID, in: space,
                credential: access)
            }
            try self.requirePhotoBackup(review, destination: destination, lease: lease)
            return access
          })
      else { throw FolderBackupRunError.fileStopped }
      let status = try await waitForBackupUpload(id, accountID: saved.id)
      try requirePhotoBackup(review, destination: destination, lease: lease)
      switch status {
      case .completed: summary.uploaded += 1
      case .alreadyPresent: summary.alreadyPresent += 1
      default: throw FolderBackupRunError.fileStopped
      }
    }
    return summary
  }

  private func requirePhotoBackup(
    _ review: PhotoBackupReview, destination: OrdinaryFolderDestination, lease: PhotoBackupRunLease
  ) throws {
    try Task.checkCancellation()
    guard lease.isOpen, folderDestinationIsCurrent(destination),
      review.accountID.utf8.elementsEqual(destination.session.account.id.utf8),
      FileVersionsContext.sameURL(review.server, destination.session.account.server),
      FileVersionsContext.sameSpace(review.space, destination.space),
      FileVersionsContext.sameURL(review.destination, destination.folder),
      !review.candidates.isEmpty
    else { throw FolderBackupRunError.destinationChanged }
    try PhotoBackupOriginalReader.require(review.access, current: { lease.isOpen })
  }
}
