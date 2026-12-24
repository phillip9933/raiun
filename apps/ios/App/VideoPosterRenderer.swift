import AVFoundation
import CoreGraphics
import Foundation
import RaiunCore
import UniformTypeIdentifiers

enum VideoPosterSource: Sendable {
  case saved(SavedVideoDescriptor, VideoPosterContainer)
  case cloud(CloudVideoPosterRangeSource)

  var length: Int64 {
    switch self {
    case .saved(let file, _): file.length
    case .cloud(let source): source.length
    }
  }

  var container: VideoPosterContainer {
    switch self {
    case .saved(_, let container): container
    case .cloud(let source): source.container
    }
  }

  var isLocal: Bool {
    if case .saved = self { return true }
    return false
  }
}

enum VideoPosterRenderer {
  static func render(source: VideoPosterSource, permit: SavedVideoPosterReadPermit)
    async throws -> SavedVideoPoster?
  {
    let dimension = SavedVideoPosterAccess.maximumDimension
    let poster = try await read(
      source: source, permit: permit,
      timeout: SavedVideoPosterAccess.maximumGenerationDuration
    ) { generator in
      generator.value.maximumSize = CGSize(width: dimension, height: dimension)
      generator.value.appliesPreferredTrackTransform = true
      let image = try await generator.value.image(at: .zero).image
      try Task.checkCancellation()
      guard permit.isValid else { throw CancellationError() }
      let time = source.isLocal ? try? await generator.value.asset.load(.duration) : nil
      return SavedVideoPoster(
        image: image, duration: time.flatMap { SavedVideoPoster.seconds($0.seconds) })
    }
    guard permit.isValid, poster.image.width <= dimension, poster.image.height <= dimension
    else { return nil }
    return poster
  }

  /// Only a registered local copy can supply a sort day. Never request a frame for sorting.
  static func creationDate(
    file: SavedVideoDescriptor, container: VideoPosterContainer, timeout: Duration
  ) async throws -> Date? {
    let permit = SavedVideoPosterReadPermit()
    let date: Date? = try await read(
      source: .saved(file, container), permit: permit, timeout: timeout
    ) { generator -> Date? in
      guard let metadata = try await generator.value.asset.load(.creationDate) else { return nil }
      try Task.checkCancellation()
      return try await metadata.load(.dateValue)
    }
    return permit.isValid && file.isUnchanged ? date : nil
  }

  /// AVFoundation receives an opaque URL. Only the admitted resource loader can supply bytes.
  private static func read<Value: Sendable>(
    source: VideoPosterSource, permit: SavedVideoPosterReadPermit, timeout: Duration,
    operation: @escaping @Sendable (VideoPosterImageGenerator) async throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    let url = URL(
      string: "raiun-video-poster://asset/\(UUID().uuidString).\(source.container.rawValue)")!
    let loader = VideoPosterResourceLoader(source: source, permit: permit, resourceURL: url)
    let asset = AVURLAsset(
      url: url,
      options: [
        AVURLAssetReferenceRestrictionsKey: NSNumber(
          value: AVAssetReferenceRestrictions.forbidAll.rawValue)
      ])
    asset.resourceLoader.setDelegate(loader, queue: loader.queue)
    let generator = VideoPosterImageGenerator(asset: asset)
    let result: Result<Value, Error>
    do {
      let value = try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Value.self) { group in
          group.addTask {
            try Task.checkCancellation()
            guard permit.isValid else { throw CancellationError() }
            return try await operation(generator)
          }
          group.addTask {
            try await Task.sleep(for: timeout)
            permit.revoke()
            generator.cancel()
            throw SavedVideoPosterError.generationTimedOut
          }
          defer { group.cancelAll() }
          guard let first = try await group.next() else {
            throw SavedVideoPosterError.generationTimedOut
          }
          return first
        }
      } onCancel: {
        permit.revoke()
        generator.cancel()
      }
      result = .success(value)
    } catch {
      result = .failure(error)
    }
    asset.cancelLoading()
    await loader.stopAndWait()
    try Task.checkCancellation()
    return try result.get()
  }
}

/// AVFoundation invokes callbacks off the calling task; its generator API owns that synchronization.
private final class VideoPosterImageGenerator: @unchecked Sendable {
  let value: AVAssetImageGenerator

  init(asset: AVAsset) { value = AVAssetImageGenerator(asset: asset) }

  func cancel() {
    value.cancelAllCGImageGeneration()
    value.asset.cancelLoading()
  }
}

/// The delegate queue owns AVFoundation requests. A cloud read is canceled and joined before
/// the renderer returns, and AVFoundation never sees the server URL or credential.
private final class VideoPosterResourceLoader: NSObject, AVAssetResourceLoaderDelegate,
  @unchecked Sendable
{
  let queue = DispatchQueue(label: "app.raiun.video-poster-resource-loader", qos: .utility)
  private let source: VideoPosterSource
  private let permit: SavedVideoPosterReadPermit
  private let resourceURL: URL
  private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
  private var cloudRead: (request: AVAssetResourceLoadingRequest, task: Task<Void, Never>)?
  private var terminalCloudError: (any Error)?
  private var savedBudget: SavedVideoReadBudget
  private var requestCount = 0
  private var stopped = false

  init(source: VideoPosterSource, permit: SavedVideoPosterReadPermit, resourceURL: URL) {
    self.source = source
    self.permit = permit
    self.resourceURL = resourceURL
    savedBudget = SavedVideoReadBudget(
      maximum: min(SavedVideoPosterAccess.maximumAggregateReadBytes, source.length * 4))
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    guard !stopped else { return false }
    let id = ObjectIdentifier(loadingRequest)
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
    let id = ObjectIdentifier(loadingRequest)
    requests[id] = nil
    if cloudRead?.request === loadingRequest { cloudRead?.task.cancel() }
  }

  func stopAndWait() async {
    if !source.isLocal { permit.revoke() }
    let task: Task<Void, Never>? = await withCheckedContinuation { continuation in
      queue.async {
        self.stopped = true
        let task = self.cloudRead?.task
        task?.cancel()
        for id in Array(self.requests.keys) { self.finish(id, error: CancellationError()) }
        continuation.resume(returning: task)
      }
    }
    await task?.value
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
    if let terminalCloudError {
      finish(id, error: terminalCloudError)
      return
    }
    if let information = request.contentInformationRequest {
      information.contentType =
        switch source.container {
        case .mp4: UTType.mpeg4Movie.identifier
        case .mov: UTType.quickTimeMovie.identifier
        }
      information.contentLength = source.length
      information.isByteRangeAccessSupported = true
      information.isEntireLengthAvailableOnDemand = source.isLocal
    }
    guard let dataRequest = request.dataRequest else {
      finish(id)
      return
    }
    do {
      let range = try remainingRange(dataRequest)
      guard !range.isEmpty else {
        finish(id)
        return
      }
      switch source {
      case .saved(let file, _):
        let count = Int(
          min(Int64(SavedVideoPosterAccess.maximumChunkBytes), range.upperBound - range.lowerBound))
        guard savedBudget.consume(Int64(count)) else { throw SavedVideoPosterError.readLimit }
        let chunk = try file.read(offset: range.lowerBound, count: count)
        try respond(id, with: chunk)
        queue.async { [weak self] in self?.process(id) }
      case .cloud(let source):
        guard cloudRead == nil else { return }
        let count = Int(
          min(
            Int64(CloudVideoPosterRangeSource.maximumChunkBytes),
            range.upperBound - range.lowerBound))
        startCloudRead(request, source: source, offset: range.lowerBound, count: count)
      }
    } catch {
      finish(id, error: error)
    }
  }

  private func remainingRange(_ request: AVAssetResourceLoadingDataRequest) throws -> Range<Int64> {
    let start = request.requestedOffset
    guard start >= 0, start <= source.length else { throw SavedVideoPosterError.invalidRange }
    let offset = max(request.currentOffset, start)
    let end: Int64
    if request.requestsAllDataToEndOfResource {
      end = source.length
    } else {
      let length = Int64(request.requestedLength)
      let available = source.length - start
      guard length >= 0, !source.isLocal || length <= available else {
        throw SavedVideoPosterError.invalidRange
      }
      end = start + min(length, available)
    }
    guard offset <= end else { throw SavedVideoPosterError.invalidRange }
    return offset..<end
  }

  private func startCloudRead(
    _ request: AVAssetResourceLoadingRequest, source: CloudVideoPosterRangeSource,
    offset: Int64, count: Int
  ) {
    let id = ObjectIdentifier(request)
    let permit = permit
    let task = Task(priority: .utility) { [weak self] in
      let result: Result<Data, Error>
      do {
        guard permit.isValid else { throw CancellationError() }
        result = .success(try await source.read(offset: offset, count: count))
      } catch {
        result = .failure(error)
      }
      guard let self else { return }
      queue.async { self.completeCloudRead(id, result: result) }
    }
    cloudRead = (request, task)
  }

  private func completeCloudRead(_ id: ObjectIdentifier, result: Result<Data, Error>) {
    cloudRead = nil
    guard !stopped else { return }
    if let request = requests[id], !request.isCancelled, !request.isFinished {
      do { try respond(id, with: result.get()) } catch {
        terminalCloudError = error
        finish(id, error: error)
      }
    } else {
      requests[id] = nil
    }
    // Callbacks can enqueue multiple overlapping ranges, but only one fetch runs at a time.
    for next in Array(requests.keys) where cloudRead == nil { process(next) }
  }

  private func respond(_ id: ObjectIdentifier, with chunk: Data) throws {
    guard permit.isValid, !stopped else { throw CancellationError() }
    requests[id]?.dataRequest?.respond(with: chunk)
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
