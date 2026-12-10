import Foundation

struct ReceivedShareImageExpectation: Sendable {
  // Keep the raw response within the existing bounded thumbnail decoder's input limit.
  static let maximumBytes = FileThumbnailClient.maximumBytes

  private let location: ReceivedShareDAV.Location
  private let tag: String
  private let length: Int64
  private let mediaType: String

  init?(_ entry: ReceivedShareDAV.Entry) {
    guard !entry.isFolder, let mediaType = entry.mediaType,
      ["image/jpeg", "image/png"].contains(mediaType),
      let size = entry.size, (1...Int64(Self.maximumBytes)).contains(size),
      let tag = try? OpenCloudClient.strongETag(entry.etag),
      ReceivedShareTextExpectation.isFullFileID(entry.location.id),
      entry.location.url.absoluteString.utf8.count <= ReceivedShareDAV.maximumLocationBytes
    else { return nil }
    location = entry.location
    self.tag = tag
    length = size
    self.mediaType = mediaType
  }

  func read(
    transport: any FileDownloadTransport, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Data {
    var request = URLRequest(
      url: location.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    request.setValue(tag, forHTTPHeaderField: "If-Match")
    request.setValue("image/jpeg, image/png", forHTTPHeaderField: "Accept")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let source = try FileDownloader.validateRequest(
      request, expectedETag: tag, expectedLength: length)
    let buffer = ReceivedShareImageBuffer(length: length)
    try await requireCurrent()
    try Task.checkCancellation()
    do {
      try await transport.receive(
        request,
        validate: { metadata in
          try await requireCurrent()
          try FileDownloader.validate(
            metadata, source: source, expectedETag: tag, expectedLength: length)
          guard metadata.url.absoluteString.utf8.elementsEqual(source.absoluteString.utf8),
            try metadata.header("Content-Length") != nil,
            let id = try metadata.header("OC-FileId"), Data(id.utf8) == location.id,
            let receivedType = try metadata.header("Content-Type"),
            receivedType.split(separator: ";", maxSplits: 1).first?
              .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == mediaType
          else { throw FileDownloadError.invalidResponse }
          try await buffer.accept()
        },
        consume: { bytes in
          try await requireCurrent()
          try await buffer.append(bytes)
        })
      try await requireCurrent()
      try Task.checkCancellation()
      let bytes = try await buffer.finish()
      let format = AccountInformationPhotoPolicy.format(bytes)
      guard
        (mediaType == "image/jpeg" && format == .jpeg)
          || (mediaType == "image/png" && format == .png)
      else { throw FileDownloadError.invalidResponse }
      try await requireCurrent()
      return bytes
    } catch {
      await buffer.discard()
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let error = error as? FileDownloadError { throw error }
      if let error = error as? CloudError { throw error }
      throw CloudError.network
    }
  }
}

private actor ReceivedShareImageBuffer {
  private enum State { case waiting, accepted, closed }
  private let length: Int64
  private var bytes = Data()
  private var state = State.waiting

  init(length: Int64) { self.length = length }

  func accept() throws {
    guard state == .waiting else { throw FileDownloadError.invalidResponse }
    state = .accepted
  }

  func append(_ chunk: Data) throws {
    try Task.checkCancellation()
    guard state == .accepted else { throw FileDownloadError.invalidResponse }
    guard Int64(chunk.count) <= length - Int64(bytes.count) else {
      throw FileDownloadError.sizeMismatch
    }
    bytes.append(chunk)
  }

  func finish() throws -> Data {
    defer { discard() }
    try Task.checkCancellation()
    guard state == .accepted else { throw FileDownloadError.invalidResponse }
    guard Int64(bytes.count) == length else { throw FileDownloadError.sizeMismatch }
    state = .closed
    return bytes
  }

  func discard() {
    state = .closed
    bytes = Data()
  }
}
