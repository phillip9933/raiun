import Darwin
import Foundation
import RaiunCore

/// Only a saved copy of the exact ordinary file can supply the Details fields.
struct SavedPhotoDetailsAccess: Sendable {
  private let source: FileVersionsContext
  let record: OfflineRecord
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  @MainActor
  init?(item: CloudItem, scene: AppLockSceneState.ID?, store: AppStore) {
    guard !store.isUITest, let scene, let revision = store.appLock.ownerSceneRevision(scene),
      let admission = try? store.appLock.captureAdmission(),
      let source = store.fileVersionsContext(for: item),
      let length = item.size, (1...Int64(SavedPhotoDetailsMetadata.maximumBytes)).contains(length),
      item.listedFileType == .image
        || FileOpeningKind.classify(filename: item.name) == .image,
      let record = store.library.offline.first(where: { Self.matches($0, source: source) })
    else { return nil }
    self.source = source
    self.record = record
    self.scene = scene
    self.revision = revision
    self.admission = admission
  }

  @MainActor
  func isCurrent(in store: AppStore, records: [OfflineRecord]) -> Bool {
    store.appLock.accepts(admission) && store.appLock.ownerSceneRevision(scene) == revision
      && store.fileVersionsContextIsCurrent(source) && records.contains(record)
  }

  static func matches(_ record: OfflineRecord, source: FileVersionsContext) -> Bool {
    record.accountID.utf8.elementsEqual(source.session.account.id.utf8)
      && record.spaceID.utf8.elementsEqual(source.space.id.utf8)
      && FileVersionsContext.sameSource(record.item, source.item)
  }

  /// The catalog validates the exact record, and this bounded read rechecks the opened file.
  nonisolated static func readFile(_ file: URL, expectedLength: Int64) throws
    -> SavedPhotoDetailsMetadata?
  {
    try Task.checkCancellation()
    guard (1...Int64(SavedPhotoDetailsMetadata.maximumBytes)).contains(expectedLength) else {
      return nil
    }
    let canonical =
      file.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + file.path) : file
    let fd = canonical.withUnsafeFileSystemRepresentation { path in
      path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC) } ?? -1
    }
    guard fd >= 0 else { return nil }
    defer { _ = Darwin.close(fd) }
    var metadata = stat()
    guard Darwin.fstat(fd, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
      metadata.st_nlink == 1, metadata.st_size == expectedLength
    else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard let bytes = try handle.read(upToCount: Int(expectedLength) + 1),
      Int64(bytes.count) == expectedLength
    else { return nil }
    try Task.checkCancellation()
    return SavedPhotoDetailsMetadata.read(from: bytes)
  }
}
