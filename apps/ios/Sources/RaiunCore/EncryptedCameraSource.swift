import CryptoKit
import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

extension FolderBackupSource {
  /// Bind the picker location before creating the bookmark. A bookmark may
  /// follow a move and still be valid for a different location.
  public static func captureCameraFolder(_ url: URL, account: CloudAccount) throws -> (Self, Data) {
    try Task.checkCancellation()
    guard url.isFileURL, url.startAccessingSecurityScopedResource() else {
      throw FolderBackupSourceError.permission
    }
    defer { url.stopAccessingSecurityScopedResource() }
    let original = try coordinatedRead(url, failure: .sourceChanged) { root in
      try cameraFolderDigest(root, expected: url)
    }
    let folder = try capture(url, account: account)
    guard try folder.cameraFolderDigest(account: account) == original else {
      throw FolderBackupSourceError.sourceChanged
    }
    return (folder, original)
  }

  /// Validate the existing grant at setup without enumerating any files.
  public func cameraFolderDigest(account: CloudAccount) throws -> Data {
    try withResolvedDirectory(account: account) { directory in
      try Self.coordinatedRead(directory, failure: .sourceChanged) { root in
        try Self.cameraFolderDigest(root, expected: directory)
      }
    }
  }

  // Bookmarks can follow a move. Bind both the exact location and the
  // directory object, without treating ordinary changes to its children as a move.
  static func cameraFolderDigest(_ root: URL, expected: URL) throws -> Data {
    guard root.isFileURL, expected.isFileURL,
      root.standardizedFileURL.path.utf8.elementsEqual(expected.standardizedFileURL.path.utf8)
    else { throw FolderBackupSourceError.sourceChanged }
    let canonical = root.resolvingSymlinksInPath().standardizedFileURL
    var info = stat()
    var resolved = stat()
    guard Darwin.lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      Darwin.lstat(canonical.path, &resolved) == 0,
      info.st_dev == resolved.st_dev, info.st_ino == resolved.st_ino
    else { throw FolderBackupSourceError.sourceChanged }
    let created = info.st_birthtimespec
    let identity =
      "raiun-camera-folder-v2/\(info.st_dev)/\(info.st_ino)/\(created.tv_sec)/\(created.tv_nsec)"
    var evidence = Data(identity.utf8)
    evidence.append(0)
    evidence.append(contentsOf: root.standardizedFileURL.path.utf8)
    evidence.append(0)
    evidence.append(contentsOf: canonical.path.utf8)
    return Data(SHA256.hash(data: evidence))
  }

  /// Reads metadata for direct, locally available media. It does not open the
  /// file or ask a provider to download it.
  public func encryptedCameraObservations(
    account: CloudAccount, setup: EncryptedCameraBackupPlan.Setup, profileRevision: UUID?
  ) throws -> [EncryptedCameraBackupPlan.File] {
    try setup.requireSource(
      profileRevision: profileRevision,
      grant: cameraGrant(sourceID: setup.sourceID, account: account),
      account: account)
    return try withResolvedDirectory(account: account) { directory in
      try Self.coordinatedRead(directory, failure: .incompleteInventory) { root in
        let initial = try Self.cameraFolderDigest(root, expected: directory)
        try setup.requireFolder(initial)
        let files = try Self.readCameraDirectory(root)
        guard try Self.cameraFolderDigest(root, expected: directory) == initial else {
          throw FolderBackupSourceError.sourceChanged
        }
        return files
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
      result.append(
        .init(
          id: "\(info.st_dev)/\(info.st_ino)", path: [name], media: media,
          size: Int64(info.st_size), modified: cameraModification(info), locallyAvailable: true,
          changeIdentifier: cameraChange(info)))
    }
    guard !failed.withLock({ $0 }) else { throw FolderBackupSourceError.incompleteInventory }
    return result
  }

  private static func cameraModification(_ info: stat) -> Date {
    Date(
      timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
        + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
  }

  private static func cameraChange(_ info: stat) -> String {
    "\(info.st_ctimespec.tv_sec)/\(info.st_ctimespec.tv_nsec)"
  }

  /// The descriptor remains bound to the admitted original after the coordinated
  /// open. Call again under a fresh grant to verify the source before submission.
  public func openEncryptedCameraOriginal(
    _ checked: EncryptedCameraSelection, account: CloudAccount,
    setup: EncryptedCameraBackupPlan.Setup, profileRevision: UUID?
  ) throws -> FileHandle {
    guard setup.canPrepareUpload, setup.activationID == checked.plan.activationID,
      setup.sourceID == checked.plan.sourceID
    else { throw FolderBackupSourceError.sourceChanged }
    try setup.requireSource(
      profileRevision: profileRevision,
      grant: cameraGrant(sourceID: setup.sourceID, account: account), account: account)
    let file = checked.file
    guard file.path.count == 1, let name = file.path.first, !name.hasPrefix("."),
      let change = file.changeIdentifier
    else { throw FolderBackupSourceError.sourceChanged }
    try EndpointPolicy.validateName(name)
    return try withResolvedDirectory(account: account) { root in
      let expected = root.appendingPathComponent(name, isDirectory: false)
      try Self.requireAvailableCameraOriginal(expected)
      return try Self.coordinatedRead(expected, failure: .sourceChanged) { url in
        let digest = try Self.cameraFolderDigest(root, expected: root)
        try setup.requireFolder(digest)
        guard
          expected.standardizedFileURL.path.utf8.elementsEqual(
            url.standardizedFileURL.path.utf8)
        else { throw FolderBackupSourceError.sourceChanged }
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw FolderBackupSourceError.sourceChanged }
        defer { _ = Darwin.close(directory) }
        let descriptor = Darwin.openat(
          directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw FolderBackupSourceError.sourceChanged }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        var named = stat()
        guard Darwin.fstat(descriptor, &info) == 0, Darwin.lstat(url.path, &named) == 0,
          info.st_dev == named.st_dev, info.st_ino == named.st_ino,
          info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
          info.st_flags & 0x4000_0000 == 0,
          "\(info.st_dev)/\(info.st_ino)" == file.id, Int64(info.st_size) == file.size,
          Self.cameraModification(info) == file.modified, Self.cameraChange(info) == change,
          try Self.cameraFolderDigest(root, expected: root) == digest
        else { throw FolderBackupSourceError.sourceChanged }
        try Self.requireAvailableCameraOriginal(url)
        return handle
      }
    }
  }

  private static func requireAvailableCameraOriginal(_ url: URL) throws {
    var info = stat()
    guard Darwin.lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_flags & 0x4000_0000 == 0
    else { throw FolderBackupSourceError.sourceChanged }
    let availability = try url.resourceValues(
      forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
    guard
      availability.isUbiquitousItem != true
        || availability.ubiquitousItemDownloadingStatus == .current
    else { throw FolderBackupSourceError.sourceChanged }
  }
}
