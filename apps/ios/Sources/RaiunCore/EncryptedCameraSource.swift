import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

extension FolderBackupSource {
  /// Validate the existing grant at setup without enumerating any files.
  public func requireCameraFolder(account: CloudAccount) throws {
    try withResolvedDirectory(account: account) { _ in () }
  }

  /// Reads metadata for direct, locally available media. It does not open the
  /// file or ask a provider to download it.
  public func encryptedCameraObservations(
    account: CloudAccount
  ) throws -> [EncryptedCameraBackupPlan.File] {
    try withResolvedDirectory(account: account) { directory in
      try Self.coordinatedRead(directory, failure: .incompleteInventory) { root in
        guard
          root.standardizedFileURL.path.utf8.elementsEqual(
            directory.standardizedFileURL.path.utf8)
        else { throw FolderBackupSourceError.sourceChanged }
        return try Self.readCameraDirectory(root)
      }
    }
  }

  private static func readCameraDirectory(_ root: URL) throws -> [EncryptedCameraBackupPlan.File] {
    let failed = Mutex(false)
    guard
      let entries = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [],
        options: [.skipsSubdirectoryDescendants, .skipsPackageDescendants],
        errorHandler: { _, _ in
          failed.withLock { $0 = true }
          return false
        })
    else { throw FolderBackupSourceError.incompleteInventory }
    var result: [EncryptedCameraBackupPlan.File] = []
    var inspected = 0
    while let item = entries.nextObject() as? URL {
      try Task.checkCancellation()
      inspected += 1
      guard inspected <= maximumEntries else { throw FolderBackupSourceError.inventoryLimit }
      let name = item.lastPathComponent
      guard !name.hasPrefix("."), (try? EndpointPolicy.validateName(name)) != nil,
        item.deletingLastPathComponent().standardizedFileURL.path.utf8.elementsEqual(
          root.standardizedFileURL.path.utf8),
        let type = UTType(filenameExtension: item.pathExtension)
      else { continue }
      let media: EncryptedCameraBackupPlan.Media
      if type.conforms(to: .image) {
        media = .photo
      } else if type.conforms(to: .movie) {
        media = .video
      } else {
        continue
      }
      var info = stat()
      let status = item.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.lstat($0, &info) } ?? -1
      }
      guard status == 0 else { throw FolderBackupSourceError.incompleteInventory }
      // Bit 0x40000000 is Darwin SF_DATALESS. A provider can expose a placeholder
      // outside iCloud, so check the flag before treating it as a local original.
      guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
        info.st_flags & 0x4000_0000 == 0, info.st_size > 0
      else { continue }
      let availability = try item.resourceValues(
        forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
      guard
        availability.isUbiquitousItem != true
          || availability.ubiquitousItemDownloadingStatus == .current
      else { continue }
      let modified = Date(
        timeIntervalSince1970:
          TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec)
          / 1_000_000_000)
      result.append(
        .init(
          id: "\(info.st_dev)/\(info.st_ino)", path: [name], media: media,
          size: Int64(info.st_size), modified: modified, locallyAvailable: true))
    }
    guard !failed.withLock({ $0 }) else { throw FolderBackupSourceError.incompleteInventory }
    return result
  }
}
