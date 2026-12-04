import Foundation

/// Reads ordinary text into bounded memory after fresh DAV identity/version checks.
/// The caller supplies credentials and must recheck its account/lifecycle admission
/// after awaiting this operation. No file, draft or upload is created.
public struct TextEditorReader: Sendable {
  private let client: OpenCloudClient
  private let transport: any FileDownloadTransport

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    downloadTransport: any FileDownloadTransport = URLSessionFileDownloadTransport()
  ) {
    client = OpenCloudClient(account: account, transport: metadataTransport)
    transport = downloadTransport
  }

  public func read(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    mimeType: String? = nil
  ) async throws -> TextEditorDocument {
    try Task.checkCancellation()
    let version = try TextEditorDocument.validateSource(item)
    guard let length = item.size else { throw TextEditorError.invalidSize }
    let request = try await client.checkedDownloadRequest(
      for: item, in: space, credential: credential)
    let source = try FileDownloader.validateRequest(
      request, expectedETag: version, expectedLength: length)
    try Task.checkCancellation()
    let buffer = TextDownloadBuffer(
      item: item, source: source, version: version, length: length, mimeType: mimeType)
    do {
      try await transport.receive(
        request,
        validate: { try await buffer.accept($0) },
        consume: { try await buffer.append($0) })
      try Task.checkCancellation()
      return try await buffer.document()
    } catch {
      await buffer.discard()
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let error = error as? TextEditorError { throw error }
      if let error = error as? FileDownloadError { throw error }
      if let error = error as? CloudError { throw error }
      throw CloudError.network
    }
  }
}

private actor TextDownloadBuffer {
  private enum State { case awaitingResponse, accepted, closed }
  private let item: CloudItem
  private let source: URL
  private let version: String
  private let length: Int64
  private var mimeType: String?
  private var state = State.awaitingResponse
  private var bytes = Data()

  init(item: CloudItem, source: URL, version: String, length: Int64, mimeType: String?) {
    self.item = item
    self.source = source
    self.version = version
    self.length = length
    self.mimeType = mimeType
  }

  func accept(_ metadata: FileDownloadMetadata) throws {
    do {
      guard state == .awaitingResponse else { throw FileDownloadError.invalidResponse }
      try FileDownloader.validate(
        metadata, source: source, expectedETag: version, expectedLength: length)
      mimeType = try metadata.header("Content-Type") ?? mimeType
      try TextEditorDocument.validateEligibility(for: item, mimeType: mimeType)
      state = .accepted
    } catch {
      discard()
      throw error
    }
  }

  func append(_ chunk: Data) throws {
    do {
      try Task.checkCancellation()
      guard state == .accepted else { throw FileDownloadError.invalidResponse }
      guard Int64(bytes.count) <= length, Int64(chunk.count) <= length - Int64(bytes.count),
        chunk.count <= TextEditorDocument.maximumBytes - bytes.count
      else { throw FileDownloadError.sizeMismatch }
      bytes.append(chunk)
    } catch {
      discard()
      throw error
    }
  }

  func document() throws -> TextEditorDocument {
    defer { discard() }
    try Task.checkCancellation()
    guard state == .accepted else { throw FileDownloadError.invalidResponse }
    guard Int64(bytes.count) == length else { throw FileDownloadError.sizeMismatch }
    return try TextEditorDocument(
      item: item, bytes: bytes, verifiedETag: version, mimeType: mimeType)
  }

  func discard() {
    state = .closed
    bytes = Data()
  }
}
