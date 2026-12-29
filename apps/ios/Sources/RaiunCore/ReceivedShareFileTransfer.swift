import Foundation

public enum ReceivedShareTransferError: Error, Equatable, Sendable {
  case permissionDenied, ancestorUnverified, changed, uploadUncertain
}

/// One version of a regular file from a verified received-folder listing.
struct ReceivedShareFileVersion: Sendable {
  let location: ReceivedShareDAV.Location
  let name: String
  let etag: String
  let length: Int64
  let mediaType: String?

  init?(_ entry: ReceivedShareDAV.Entry) {
    guard !entry.isFolder, let size = entry.size,
      (0...Int64(OrdinaryFileCopyReader.maximumBytes)).contains(size),
      let etag = try? OpenCloudClient.strongETag(entry.etag),
      (try? OrdinaryFileCopyReader.validateName(entry.name)) != nil,
      ReceivedShareTextExpectation.isFullFileID(entry.location.id),
      entry.location.url.absoluteString.utf8.count <= ReceivedShareDAV.maximumLocationBytes
    else { return nil }
    location = entry.location
    name = entry.name
    self.etag = etag
    length = size
    mediaType = entry.mediaType
  }

  func matches(_ entry: ReceivedShareDAV.Entry) -> Bool {
    !entry.isFolder && location.matches(entry.location) && name.utf8.elementsEqual(entry.name.utf8)
      && entry.etag?.utf8.elementsEqual(etag.utf8) == true && entry.size == length
      && entry.mediaType == mediaType
  }

  func matches(_ version: Self) -> Bool {
    location.matches(version.location) && name.utf8.elementsEqual(version.name.utf8)
      && etag.utf8.elementsEqual(version.etag.utf8) && length == version.length
      && mediaType == version.mediaType
  }

  var isText: Bool {
    mediaType == "text/plain" && length <= Int64(ReceivedShareTextExpectation.maximumBytes)
  }

  var isImage: Bool {
    (mediaType == "image/jpeg" || mediaType == "image/png")
      && (1...Int64(ReceivedShareImageExpectation.maximumBytes)).contains(length)
  }

  var isPDF: Bool {
    name.lowercased().hasSuffix(".pdf") && mediaType == "application/pdf" && length > 0
  }

  func read(
    transport: any FileDownloadTransport, authorization: String, disallowsCellular: Bool,
    requireCurrent: @Sendable () async throws -> Void
  ) async throws -> Data {
    var request = URLRequest(
      url: location.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    if disallowsCellular { request.allowsCellularAccess = false }
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    request.setValue(etag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let source = try FileDownloader.validateRequest(
      request, expectedETag: etag, expectedLength: length)
    let buffer = ReceivedShareCopyBuffer(length: length)
    try await requireCurrent()
    try Task.checkCancellation()
    try await transport.receive(
      request,
      validate: { metadata in
        try await requireCurrent()
        try FileDownloader.validate(
          metadata, source: source, expectedETag: etag, expectedLength: length)
        guard metadata.url.absoluteString.utf8.elementsEqual(source.absoluteString.utf8),
          try metadata.header("Content-Length") != nil,
          let id = try metadata.header("OC-FileId"), Data(id.utf8) == location.id
        else { throw FileDownloadError.invalidResponse }
        let type = try metadata.header("Content-Type")?
          .split(separator: ";", maxSplits: 1).first?
          .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard type != "application/vnd.opencloud.vault", mediaType == nil || mediaType == type
        else { throw FileDownloadError.invalidResponse }
        try await buffer.accept()
      },
      consume: { chunk in
        try await requireCurrent()
        try await buffer.append(chunk)
      })
    try await requireCurrent()
    return try await buffer.finish()
  }
}

private actor ReceivedShareCopyBuffer {
  let length: Int64
  private var accepted = false
  private var bytes = Data()

  init(length: Int64) { self.length = length }

  func accept() throws {
    guard !accepted else { throw FileDownloadError.invalidResponse }
    accepted = true
  }

  func append(_ chunk: Data) throws {
    try Task.checkCancellation()
    guard accepted, Int64(chunk.count) <= length - Int64(bytes.count) else {
      throw FileDownloadError.sizeMismatch
    }
    bytes.append(chunk)
  }

  func finish() throws -> Data {
    try Task.checkCancellation()
    guard accepted, Int64(bytes.count) == length else { throw FileDownloadError.sizeMismatch }
    return bytes
  }
}
