import Foundation
import Synchronization

extension OpenCloudClient {
  /// Never bypass a scoped or synthetic HTTP adapter with a live session.
  var nativeSyncTransport: Bool {
    (transport as? URLSessionTransport)?.allowsNativeFileTransfers == true
  }

  func receiveSyncStage(
    _ request: URLRequest, expectedETag: String, expectedLength: Int64,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> FolderSyncStage {
    let source = try FileDownloader.validateRequest(
      request, expectedETag: expectedETag, expectedLength: expectedLength)
    let reader: any FileDownloadTransport
    if let adapter = transport as? any FileDownloadTransport {
      reader = adapter
    } else if nativeSyncTransport {
      reader = URLSessionFileDownloadTransport()
    } else {
      throw FileDownloadError.invalidRequest
    }
    try await requireCurrent()
    let stage = try FolderSyncStage(expectedSize: expectedLength)
    let admitted = Mutex(false)
    do {
      try await requireCurrent()
      try await reader.receive(request) { metadata in
        try await requireCurrent()
        try FileDownloader.validate(
          metadata, source: source, expectedETag: expectedETag, expectedLength: expectedLength)
        try admitted.withLock { seen in
          guard !seen, metadata.url.absoluteString.utf8.elementsEqual(source.absoluteString.utf8)
          else {
            throw FileDownloadError.invalidResponse
          }
          seen = true
        }
      } consume: { chunk in
        guard admitted.withLock({ $0 }) else { throw FileDownloadError.invalidResponse }
        try await requireCurrent()
        try stage.append(chunk)
      }
      try await requireCurrent()
      guard admitted.withLock({ $0 }) else { throw FileDownloadError.invalidResponse }
      try stage.seal()
      return stage
    } catch {
      try stage.discard()
      throw error
    }
  }

  func sendSyncStage(
    _ request: URLRequest, stage: FolderSyncStage, expected: Set<Int>,
    deadline: ContinuousClock.Instant? = nil,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> HTTPResponse {
    let validated = try UploadRequest(request)
    guard validated.length == stage.size else { throw FileUploadError.sizeMismatch }
    let writer: any FileUploadTransport
    if let adapter = transport as? any FileUploadTransport {
      writer = adapter
    } else if nativeSyncTransport {
      writer = URLSessionFileUploadTransport(syncAdmission: {
        try await requireCurrent()
        _ = try stage.uploadURL()
        try FolderSyncPreview.requireTimeRemaining(until: deadline)
      })
    } else {
      throw FileUploadError.invalidRequest
    }
    let limit = 64 * 1024
    try await requireCurrent()
    // The seal hashes the input chunks. Rehash the actual file in bounded
    // chunks, then recheck access and the file snapshot before handing it off.
    try stage.read(
      requireCurrent: { try FolderSyncPreview.requireTimeRemaining(until: deadline) },
      consume: { _ in })
    try await requireCurrent()
    try Task.checkCancellation()
    try FolderSyncPreview.requireTimeRemaining(until: deadline)
    let result = try await writer.upload(
      request, from: stage.uploadURL(), maximumResponseBytes: limit)
    try Task.checkCancellation()
    try await requireCurrent()
    try validated.validate(result, maximumResponseBytes: limit)
    guard result.contentRange == nil, expected.contains(result.status),
      result.url.absoluteString.utf8.elementsEqual(validated.destination.absoluteString.utf8)
    else { throw FileUploadError.invalidResponse }
    return HTTPResponse(status: result.status, body: Data(), url: result.url, etag: result.etag)
  }
}
