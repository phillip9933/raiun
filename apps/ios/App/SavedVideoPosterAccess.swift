import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import RaiunCore
import UniformTypeIdentifiers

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

  enum Container: Sendable {
    case mp4
    case mov

    var typeIdentifier: String {
      switch self {
      case .mp4: UTType.mpeg4Movie.identifier
      case .mov: UTType.quickTimeMovie.identifier
      }
    }

    var schemeExtension: String {
      switch self {
      case .mp4: "mp4"
      case .mov: "mov"
      }
    }
  }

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
    switch (name as NSString).pathExtension.lowercased() {
    case "mp4": .mp4
    case "mov": .mov
    default: nil
    }
  }

  nonisolated static func makePoster(
    file: URL, expectedLength: Int64, container: Container, permit: SavedVideoPosterReadPermit
  ) async throws -> SavedVideoPoster? {
    try Task.checkCancellation()
    let descriptor = try SavedVideoDescriptor.open(
      file, expectedLength: expectedLength, container: container)
    let url = URL(
      string: "raiun-offline-video://saved/\(UUID().uuidString).\(container.schemeExtension)")!
    let loader = SavedVideoResourceLoader(
      descriptor: descriptor, container: container, permit: permit, resourceURL: url)
    let asset = AVURLAsset(
      url: url,
      options: [
        AVURLAssetReferenceRestrictionsKey: NSNumber(
          value: AVAssetReferenceRestrictions.forbidAll.rawValue)
      ])
    asset.resourceLoader.setDelegate(loader, queue: loader.queue)
    defer {
      loader.stopAndWait()
      asset.cancelLoading()
    }
    let generator = SavedVideoImageGenerator(asset: asset)
    generator.value.maximumSize = CGSize(width: maximumDimension, height: maximumDimension)
    generator.value.appliesPreferredTrackTransform = true
    return try await withTaskCancellationHandler {
      let poster = try await withThrowingTaskGroup(of: SavedVideoPoster.self) { group in
        group.addTask {
          try Task.checkCancellation()
          guard permit.isValid else { throw CancellationError() }
          let image = try await generator.value.image(at: .zero).image
          try Task.checkCancellation()
          guard permit.isValid else { throw CancellationError() }
          // The same descriptor, byte limit, revocation and timer cover both reads.
          let time = try? await generator.value.asset.load(.duration)
          return SavedVideoPoster(
            image: image, duration: time.flatMap { SavedVideoPoster.seconds($0.seconds) })
        }
        group.addTask {
          try await Task.sleep(for: maximumGenerationDuration)
          permit.revoke()
          generator.cancel()
          throw SavedVideoPosterError.generationTimedOut
        }
        defer { group.cancelAll() }
        guard let poster = try await group.next() else {
          throw SavedVideoPosterError.generationTimedOut
        }
        return poster
      }
      try Task.checkCancellation()
      guard permit.isValid, descriptor.isUnchanged,
        poster.image.width <= maximumDimension, poster.image.height <= maximumDimension
      else { return nil }
      return poster
    } onCancel: {
      permit.revoke()
      generator.cancel()
    }
  }
}

/// AVFoundation invokes callbacks off the calling task; its generator API owns that synchronization.
private final class SavedVideoImageGenerator: @unchecked Sendable {
  let value: AVAssetImageGenerator

  init(asset: AVAsset) { value = AVAssetImageGenerator(asset: asset) }

  func cancel() {
    value.cancelAllCGImageGeneration()
    value.asset.cancelLoading()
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
    let boxLength = header.prefix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
    guard header.count == 12, boxLength >= 16, Int64(boxLength) <= info.st_size,
      header[4..<8].elementsEqual(Data("ftyp".utf8)),
      Self.acceptsBrand(header[8..<12], container: container)
    else { throw SavedVideoPosterError.invalidContainer }
    return descriptor
  }

  private static func acceptsBrand(
    _ data: Data.SubSequence, container: SavedVideoPosterAccess.Container
  )
    -> Bool
  {
    let brand = String(decoding: data, as: UTF8.self)
    return switch container {
    case .mov: brand == "qt  "
    case .mp4: ["isom", "iso2", "mp41", "mp42", "avc1", "M4V ", "dash"].contains(brand)
    }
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

/// AVFoundation sees a synthetic URL; all media bytes come from the validated open inode.
private final class SavedVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked
  Sendable
{
  let queue = DispatchQueue(label: "app.raiun.saved-video-resource-loader", qos: .utility)
  private let descriptor: SavedVideoDescriptor
  private let container: SavedVideoPosterAccess.Container
  private let permit: SavedVideoPosterReadPermit
  private let resourceURL: URL
  private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
  private var budget: SavedVideoReadBudget
  private var requestCount = 0
  private var stopped = false

  init(
    descriptor: SavedVideoDescriptor, container: SavedVideoPosterAccess.Container,
    permit: SavedVideoPosterReadPermit, resourceURL: URL
  ) {
    self.descriptor = descriptor
    self.container = container
    self.permit = permit
    self.resourceURL = resourceURL
    budget = SavedVideoReadBudget(
      maximum: min(SavedVideoPosterAccess.maximumAggregateReadBytes, descriptor.length * 4))
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    guard !stopped else { return false }
    let id = ObjectIdentifier(loadingRequest)
    guard !stopped else {
      loadingRequest.finishLoading(with: CancellationError())
      return true
    }
    requests[id] = loadingRequest
    requestCount += 1
    guard loadingRequest.request.url?.absoluteString == resourceURL.absoluteString,
      requestCount <= 256
    else {
      finish(id, error: SavedVideoPosterError.invalidRequest)
      return true
    }
    process(id)
    return true
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    requests[ObjectIdentifier(loadingRequest)] = nil
  }

  func stopAndWait() {
    queue.sync {
      stopped = true
      for id in Array(requests.keys) { finish(id, error: CancellationError()) }
    }
  }

  private func process(_ id: ObjectIdentifier) {
    guard let request = requests[id] else { return }
    if request.isFinished || request.isCancelled {
      requests[id] = nil
      return
    }
    guard permit.isValid, !stopped else {
      finish(id, error: CancellationError())
      return
    }
    if let information = request.contentInformationRequest {
      information.contentType = container.typeIdentifier
      information.contentLength = descriptor.length
      information.isByteRangeAccessSupported = true
      information.isEntireLengthAvailableOnDemand = true
    }
    guard let dataRequest = request.dataRequest else {
      finish(id)
      return
    }
    guard dataRequest.requestedOffset >= 0, dataRequest.requestedOffset <= descriptor.length else {
      finish(id, error: SavedVideoPosterError.invalidRange)
      return
    }
    let offset = max(dataRequest.currentOffset, dataRequest.requestedOffset)
    let end: Int64
    if dataRequest.requestsAllDataToEndOfResource {
      end = descriptor.length
    } else {
      guard dataRequest.requestedLength >= 0,
        Int64(dataRequest.requestedLength) <= descriptor.length - dataRequest.requestedOffset
      else {
        finish(id, error: SavedVideoPosterError.invalidRange)
        return
      }
      end = dataRequest.requestedOffset + Int64(dataRequest.requestedLength)
    }
    guard offset >= 0, offset <= end else {
      finish(id, error: SavedVideoPosterError.invalidRange)
      return
    }
    guard offset < end else {
      finish(id)
      return
    }
    let count = Int(min(Int64(SavedVideoPosterAccess.maximumChunkBytes), end - offset))
    guard budget.consume(Int64(count)) else {
      finish(id, error: SavedVideoPosterError.readLimit)
      return
    }
    do {
      let chunk = try descriptor.read(offset: offset, count: count)
      guard permit.isValid else {
        finish(id, error: CancellationError())
        return
      }
      dataRequest.respond(with: chunk)
      queue.async { [weak self] in self?.process(id) }
    } catch {
      finish(id, error: error)
    }
  }

  private func finish(_ id: ObjectIdentifier, error: Error? = nil) {
    guard let request = requests.removeValue(forKey: id), !request.isFinished, !request.isCancelled
    else { return }
    if let error {
      request.finishLoading(with: error)
    } else {
      request.finishLoading()
    }
  }
}
