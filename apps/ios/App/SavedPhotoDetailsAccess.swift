import Darwin
import Foundation
import RaiunCore

/// Admits the saved copy of an exact ordinary image for Details or a thumbnail.
struct SavedPhotoDetailsAccess: Sendable {
  private let source: FileVersionsContext
  let record: OfflineRecord
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  @MainActor
  init?(
    item: CloudItem, scene: AppLockSceneState.ID?, store: AppStore,
    maximumBytes: Int = SavedPhotoDetailsMetadata.maximumBytes, records: [OfflineRecord]? = nil
  ) {
    guard !store.isUITest, let scene, let revision = store.appLock.ownerSceneRevision(scene),
      let admission = try? store.appLock.captureAdmission(),
      let source = store.fileVersionsContext(for: item),
      let length = item.size, length > 0, length <= Int64(maximumBytes),
      item.listedFileType == .image
        || FileOpeningKind.classify(filename: item.name) == .image,
      let record = (records ?? store.library.offline).first(where: {
        Self.matches($0, source: source)
      })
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

  /// Reuse the registered App Lock operation for this disk-only read.
  @MainActor
  func thumbnailBytes(in store: AppStore) async throws -> Data? {
    try await Self.thumbnailBytes(for: record, in: store) {
      isCurrent(in: store, records: store.library.offline)
    }
  }

  @MainActor
  static func thumbnailBytes(
    for record: OfflineRecord, in store: AppStore, current: @MainActor () -> Bool
  ) async throws -> Data? {
    guard !Task.isCancelled, current(), let size = record.item.size,
      size > 0, size <= Int64(FileThumbnailClient.maximumBytes)
    else { return nil }
    let file: URL
    do { file = try store.library.previewURL(record) } catch { return nil }
    let bytes = try await store.network {
      let reader = Task.detached(priority: .utility) {
        try Self.readBytes(
          file, expectedLength: size, maximumBytes: FileThumbnailClient.maximumBytes)
      }
      return try await withTaskCancellationHandler {
        try await reader.value
      } onCancel: {
        reader.cancel()
      }
    }
    try Task.checkCancellation()
    return current() ? bytes : nil
  }

  nonisolated static func readFile(_ file: URL, expectedLength: Int64) throws
    -> SavedPhotoDetailsMetadata?
  {
    try readBytes(
      file, expectedLength: expectedLength, maximumBytes: SavedPhotoDetailsMetadata.maximumBytes
    ).flatMap(SavedPhotoDetailsMetadata.read(from:))
  }

  /// The catalog validates the exact record, and this bounded read rechecks the opened file.
  nonisolated static func readBytes(_ file: URL, expectedLength: Int64, maximumBytes: Int) throws
    -> Data?
  {
    try Task.checkCancellation()
    guard expectedLength > 0, expectedLength <= Int64(maximumBytes), expectedLength < Int64(Int.max)
    else { return nil }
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
    return bytes
  }
}
