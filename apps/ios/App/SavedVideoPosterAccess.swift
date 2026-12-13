import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import RaiunCore

struct SavedVideoPoster: Sendable {
  let image: CGImage
  let duration: Int?

  static func seconds(_ value: Double) -> Int? {
    guard value.isFinite, value > 0, let seconds = Int(exactly: value.rounded(.down)) else {
      return nil
    }
    return max(1, seconds)
  }
}

/// Admits only an exact, already-saved ordinary MP4 or QuickTime copy.
struct SavedVideoPosterAccess: Sendable {
  static let maximumSourceBytes: Int64 = 64 * 1_024 * 1_024
  static let maximumAggregateReadBytes: Int64 = 256 * 1_024 * 1_024
  static let maximumChunkBytes = 64 * 1_024
  static let maximumDimension = 512
  static let maximumGenerationDuration: Duration = .seconds(5)

  typealias Container = VideoPosterContainer

  private let source: FileVersionsContext
  let record: OfflineRecord
  private let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  @MainActor
  init?(
    item: CloudItem, scene: AppLockSceneState.ID?, store: AppStore,
    records: [OfflineRecord]? = nil
  ) {
    guard !store.isUITest, let scene, let revision = store.appLock.ownerSceneRevision(scene),
      let admission = try? store.appLock.captureAdmission(),
      let source = store.fileVersionsContext(for: item),
      Self.isCandidate(item),
      let record = (records ?? store.library.offline).first(where: {
        SavedPhotoDetailsAccess.matches($0, source: source)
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

  @MainActor
  func poster(in store: AppStore) async throws -> SavedVideoPoster? {
    try await Self.poster(for: record, in: store) {
      isCurrent(in: store, records: store.library.offline)
    }
  }

  /// Reuse the registered App Lock operation for this disk-only render.
  @MainActor
  static func poster(
    for record: OfflineRecord, in store: AppStore, current: @MainActor () -> Bool
  ) async throws -> SavedVideoPoster? {
    guard !Task.isCancelled, current(), Self.isCandidate(record.item),
      let size = record.item.size, let container = Self.container(for: record.item.name)
    else { return nil }
    let file: URL
    do { file = try store.library.previewURL(record) } catch { return nil }
    let result = try await store.network {
      let permit = SavedVideoPosterReadPermit()
      let reader = Task.detached(priority: .utility) {
        try await Self.makePoster(
          file: file, expectedLength: size, container: container, permit: permit)
      }
      return try await withTaskCancellationHandler {
        try await reader.value
      } onCancel: {
        permit.revoke()
        reader.cancel()
      }
    }
    try Task.checkCancellation()
    return current() ? result : nil
  }

  static func isCandidate(_ item: CloudItem) -> Bool {
    guard let size = item.size, (16...maximumSourceBytes).contains(size),
      !item.isFolder, !item.isEncryptedBoundary, container(for: item.name) != nil
    else { return false }
    return item.listedFileType == nil || item.listedFileType == .video
  }

  static func container(for name: String) -> Container? {
    Container(filename: name)
  }

  nonisolated static func makePoster(
    file: URL, expectedLength: Int64, container: Container, permit: SavedVideoPosterReadPermit
  ) async throws -> SavedVideoPoster? {
    try Task.checkCancellation()
    let descriptor = try SavedVideoDescriptor.open(
      file, expectedLength: expectedLength, container: container)
    let result = try await VideoPosterRenderer.render(
      source: .saved(descriptor, container), permit: permit)
    return permit.isValid && descriptor.isUnchanged ? result : nil
  }
}

/// A small synchronous cancellation latch usable by AVFoundation's delegate queue.
final class SavedVideoPosterReadPermit: @unchecked Sendable {
  private let lock = NSLock()
  private var valid = true

  var isValid: Bool {
    lock.lock()
    defer { lock.unlock() }
    return valid
  }

  func revoke() {
    lock.lock()
    valid = false
    lock.unlock()
  }
}

final class SavedVideoDescriptor: @unchecked Sendable {
  let value: Int32
  let length: Int64

  private let modified: timespec
  private let changed: timespec

  private init(value: Int32, info: stat) {
    self.value = value
    length = info.st_size
    modified = info.st_mtimespec
    changed = info.st_ctimespec
  }

  var isUnchanged: Bool {
    var info = stat()
    return Darwin.fstat(value, &info) == 0 && info.st_nlink == 1 && info.st_size == length
      && info.st_mtimespec.tv_sec == modified.tv_sec
      && info.st_mtimespec.tv_nsec == modified.tv_nsec
      && info.st_ctimespec.tv_sec == changed.tv_sec
      && info.st_ctimespec.tv_nsec == changed.tv_nsec
  }

  deinit { _ = Darwin.close(value) }

  static func open(_ file: URL, expectedLength: Int64, container: SavedVideoPosterAccess.Container)
    throws -> SavedVideoDescriptor
  {
    guard file.isFileURL, expectedLength >= 12,
      expectedLength <= SavedVideoPosterAccess.maximumSourceBytes
    else { throw SavedVideoPosterError.invalidSource }
    let canonical =
      file.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + file.path) : file
    let value = canonical.withUnsafeFileSystemRepresentation { path in
      path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC) } ?? -1
    }
    guard value >= 0 else { throw SavedVideoPosterError.invalidSource }
    var info = stat()
    guard Darwin.fstat(value, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_size == expectedLength
    else {
      _ = Darwin.close(value)
      throw SavedVideoPosterError.invalidSource
    }
    let descriptor = SavedVideoDescriptor(value: value, info: info)
    let header = try descriptor.read(offset: 0, count: 12)
    guard container.acceptsHeader(header, length: info.st_size) else {
      throw SavedVideoPosterError.invalidContainer
    }
    return descriptor
  }

  func read(offset: Int64, count: Int) throws -> Data {
    guard count >= 0, count <= SavedVideoPosterAccess.maximumChunkBytes,
      offset >= 0, offset <= length, Int64(count) <= length - offset
    else { throw SavedVideoPosterError.invalidRange }
    var bytes = Data(count: count)
    let readCount = bytes.withUnsafeMutableBytes { buffer -> Int in
      guard let base = buffer.baseAddress else { return count == 0 ? 0 : -1 }
      var total = 0
      while total < count {
        let read = Darwin.pread(
          value, base.advanced(by: total), count - total, off_t(offset) + off_t(total))
        if read < 0 && errno == EINTR { continue }
        if read <= 0 { return -1 }
        total += read
      }
      return total
    }
    guard readCount == count else { throw SavedVideoPosterError.shortRead }
    return bytes
  }
}

enum SavedVideoPosterError: Error {
  case invalidSource, invalidContainer, invalidRequest, invalidRange, readLimit, shortRead,
    generationTimedOut
}

struct SavedVideoReadBudget {
  let maximum: Int64
  private(set) var consumed: Int64 = 0

  mutating func consume(_ count: Int64) -> Bool {
    guard count > 0, count <= maximum - consumed else { return false }
    consumed += count
    return true
  }
}
