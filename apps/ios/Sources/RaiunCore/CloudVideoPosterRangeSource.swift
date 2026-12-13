import Foundation

public enum VideoPosterContainer: String, Sendable {
  case mp4, mov

  public init?(filename: String) {
    self.init(rawValue: (filename as NSString).pathExtension.lowercased())
  }

  public func acceptsHeader(_ header: Data, length: Int64) -> Bool {
    guard header.count == 12, header.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8) else {
      return false
    }
    let boxLength = header.prefix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
    guard boxLength >= 16, Int64(boxLength) <= length else { return false }
    let brand = String(decoding: header.suffix(4), as: UTF8.self)
    return switch self {
    case .mov: brand == "qt  "
    case .mp4: ["isom", "iso2", "mp41", "mp42", "avc1", "M4V ", "dash"].contains(brand)
    }
  }
}

/// A foreground, exact-version source for an AVFoundation poster. It supplies bounded
/// byte ranges to a caller that owns the active scene and prevents further work on revocation.
public struct CloudVideoPosterRangeSource: Sendable {
  public static let maximumChunkBytes = 256 * 1_024
  public static let maximumReadBytes: Int64 = 2 * 1_024 * 1_024
  public static let maximumReads = 24
  private static let maximumSourceBytes: Int64 = 512 * 1_024 * 1_024

  public let length: Int64
  public let container: VideoPosterContainer
  private let resourceID: String
  private let tag: String
  private let source: URL
  private let request: URLRequest
  private let transport: any FileDownloadTransport
  private let requireCurrent: @Sendable () async throws -> Void
  private let budget = CloudVideoRangeBudget()

  public static func supports(_ item: CloudItem) -> Bool {
    !item.isFolder && !item.isEncryptedBoundary
      && (item.listedFileType == nil || item.listedFileType == .video)
      && item.size.map { (16...maximumSourceBytes).contains($0) } == true
      && container(for: item) != nil
      && (try? OpenCloudClient.strongETag(item.etag)) != nil
  }

  private static func container(for item: CloudItem) -> VideoPosterContainer? {
    if let container = VideoPosterContainer(filename: item.name) { return container }
    guard (item.name as NSString).pathExtension.isEmpty else { return nil }
    return switch item.listedContentType {
    case "video/mp4": .mp4
    case "video/quicktime": .mov
    default: nil
    }
  }

  public static func prepare(
    account: CloudAccount, item: CloudItem, space: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void,
    metadataTransport: any HTTPTransport = URLSessionTransport(),
    rangeTransport: any FileDownloadTransport = URLSessionFileDownloadTransport()
  ) async throws -> Self {
    try Task.checkCancellation()
    let client = OpenCloudClient(
      account: account,
      transport: ScopedReadTransport(base: metadataTransport, requireCurrent: requireCurrent),
      networkPolicy: .unmeteredOnly)
    let source = try Self(
      item: item, request: client.downloadRequest(for: item, in: space, credential: credential),
      transport: rangeTransport, requireCurrent: requireCurrent)
    try await requireCurrent()
    try await client.checkOrdinaryDocumentAppItem(item, in: space, credential: credential)
    try await requireCurrent()
    try Task.checkCancellation()
    return source
  }

  init(
    item: CloudItem, request: URLRequest, transport: any FileDownloadTransport,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) throws {
    guard Self.supports(item), !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      item.id.utf8.count <= 4_096,
      !item.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      let length = item.size, let container = Self.container(for: item)
    else { throw FileDownloadError.invalidRequest }
    let tag = try OpenCloudClient.strongETag(item.etag)
    let url = try FileDownloader.validateRequest(request, expectedETag: tag, expectedLength: length)
    guard url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8) else {
      throw FileDownloadError.invalidRequest
    }
    var request = request
    request.timeoutInterval = 5
    request.httpShouldHandleCookies = false
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue(
      "video/mp4, video/quicktime, application/octet-stream", forHTTPHeaderField: "Accept")
    HTTPNetworkPolicy.unmeteredOnly.apply(to: &request)
    #if canImport(Darwin)
      request.allowsConstrainedNetworkAccess = false
    #endif
    self.length = length
    self.container = container
    resourceID = item.id
    self.tag = tag
    source = url
    self.request = request
    self.transport = transport
    self.requireCurrent = requireCurrent
  }

  public func read(offset: Int64, count: Int) async throws -> Data {
    guard offset >= 0, offset < length, (1...Self.maximumChunkBytes).contains(count),
      Int64(count) <= length - offset
    else { throw FileDownloadError.invalidRequest }
    let range = "\(offset)-\(offset + Int64(count) - 1)"
    var request = request
    request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
    try Task.checkCancellation()
    try await budget.consume(count)
    try await requireCurrent()
    try Task.checkCancellation()
    let buffer = CloudVideoRangeBuffer(length: count)
    do {
      try await transport.receive(
        request,
        validate: { metadata in
          try await requireCurrent()
          try validate(metadata, expectedRange: "bytes \(range)/\(length)", count: count)
          try await buffer.accept()
        },
        consume: { bytes in
          try await requireCurrent()
          try await buffer.append(bytes)
        })
      try await requireCurrent()
      try Task.checkCancellation()
      return try await buffer.finish()
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as FileDownloadError {
      throw error
    } catch let error as CloudError {
      throw error
    } catch {
      throw CloudError.network
    }
  }

  private func validate(_ metadata: FileDownloadMetadata, expectedRange: String, count: Int) throws
  {
    try Task.checkCancellation()
    guard metadata.status == 206,
      metadata.url.absoluteString.utf8.elementsEqual(source.absoluteString.utf8),
      try metadata.header("Content-Range") == expectedRange
    else { throw FileDownloadError.invalidResponse }
    guard let etag = try metadata.header("ETag"), etag.utf8.elementsEqual(tag.utf8),
      let id = try metadata.header("OC-FileId"), id.utf8.elementsEqual(resourceID.utf8)
    else { throw FileDownloadError.versionMismatch }
    if let encoding = try metadata.header("Content-Encoding"), encoding.lowercased() != "identity" {
      throw FileDownloadError.unexpectedEncoding
    }
    guard try metadata.header("Content-Length") == String(count) else {
      throw FileDownloadError.sizeMismatch
    }
  }
}

private actor CloudVideoRangeBudget {
  private var reads = 0
  private var bytes: Int64 = 0

  func consume(_ count: Int) throws {
    guard reads < CloudVideoPosterRangeSource.maximumReads,
      Int64(count) <= CloudVideoPosterRangeSource.maximumReadBytes - bytes
    else { throw CloudError.responseTooLarge }
    reads += 1
    bytes += Int64(count)
  }
}

private actor CloudVideoRangeBuffer {
  private let length: Int
  private var data: Data?

  init(length: Int) { self.length = length }

  func accept() throws {
    guard data == nil else { throw FileDownloadError.invalidResponse }
    data = Data()
    data?.reserveCapacity(length)
  }

  func append(_ bytes: Data) throws {
    try Task.checkCancellation()
    guard let count = data?.count, bytes.count <= length - count else {
      throw FileDownloadError.sizeMismatch
    }
    data?.append(bytes)
  }

  func finish() throws -> Data {
    try Task.checkCancellation()
    defer { data = nil }
    guard let data, data.count == length else { throw FileDownloadError.sizeMismatch }
    return data
  }
}
