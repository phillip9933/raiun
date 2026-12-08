import Foundation

/// A fresh DAV revision used only for the read that follows immediately.
struct ReceivedShareTextExpectation: Sendable {
  // DEV-LIMIT(IOS-022): The received-file preview is limited to small plain text.
  static let maximumBytes = TextEditorDocument.maximumBytes

  private let location: ReceivedShareDAV.Location
  private let tag: String
  private let length: Int64

  init?(_ entry: ReceivedShareDAV.Entry) {
    guard !entry.isFolder, entry.mediaType == "text/plain",
      let size = entry.size, (0...Int64(Self.maximumBytes)).contains(size),
      let tag = try? OpenCloudClient.strongETag(entry.etag),
      Self.isFullFileID(entry.location.id),
      entry.location.url.absoluteString.utf8.count <= ReceivedShareDAV.maximumLocationBytes
    else { return nil }
    location = entry.location
    self.tag = tag
    length = size
  }

  func read(
    transport: any FileDownloadTransport, authorization: String,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> String {
    var request = URLRequest(url: location.url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    request.setValue(tag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let source = try FileDownloader.validateRequest(
      request, expectedETag: tag, expectedLength: length)
    let buffer = ReceivedShareTextBuffer(length: length)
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
            let media = try metadata.header("Content-Type"),
            media.split(separator: ";", maxSplits: 1).first?
              .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "text/plain"
          else { throw FileDownloadError.invalidResponse }
          try await buffer.accept()
        },
        consume: { bytes in
          try await requireCurrent()
          try await buffer.append(bytes)
        })
      try await requireCurrent()
      try Task.checkCancellation()
      return try await buffer.finish()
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

  /// Accept only Reva's complete storage, space, and opaque item identity.
  private static func isFullFileID(_ id: Data) -> Bool {
    let storage = id.split(separator: 36, omittingEmptySubsequences: false)
    guard storage.count == 2 else { return false }
    let tail = storage[1].split(separator: 33, omittingEmptySubsequences: false)
    guard tail.count == 2 else { return false }
    return [storage[0], tail[0], tail[1]].allSatisfy { part in
      !part.isEmpty
        && part.allSatisfy {
          (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
  }
}

private actor ReceivedShareTextBuffer {
  private enum State {
    case waiting
    case accepted
    case closed
  }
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

  func finish() throws -> String {
    defer { discard() }
    try Task.checkCancellation()
    guard state == .accepted else { throw FileDownloadError.invalidResponse }
    guard Int64(bytes.count) == length else { throw FileDownloadError.sizeMismatch }
    guard let text = String(validating: bytes, as: UTF8.self),
      (try? TextEditorDocument.validateText(text)) != nil
    else {
      throw FileDownloadError.invalidResponse
    }
    return text
  }

  func discard() {
    state = .closed
    bytes = Data()
  }
}
