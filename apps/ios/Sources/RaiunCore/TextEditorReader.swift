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
    let (bytes, responseType) = try await download(
      for: item, in: space, credential: credential, version: version, mimeType: mimeType
    ) { try TextEditorDocument.validateEligibility(for: item, mimeType: $0) }
    return try TextEditorDocument(
      item: item, bytes: bytes, verifiedETag: version, mimeType: responseType)
  }

  /// Read a historical revision whose exact endpoint and metadata were already admitted.
  public func readPreparedVersion(
    _ request: URLRequest, for item: CloudItem
  ) async throws -> TextEditorDocument {
    try Task.checkCancellation()
    let version = try TextEditorDocument.validateSource(item)
    try TextEditorDocument.validateEligibility(for: item)
    guard let length = item.size else { throw TextEditorError.invalidSize }
    let (bytes, responseType) = try await receive(
      request, version: version, length: length, mimeType: nil, requireExactURL: true
    ) { try TextEditorDocument.validateEligibility(for: item, mimeType: $0) }
    return try TextEditorDocument(
      item: item, bytes: bytes, verifiedETag: version, mimeType: responseType)
  }

  /// Checks the captured note before the caller obtains an account credential.
  public static func validateCloudNoteSource(_ item: CloudItem) throws {
    _ = try VersionedCloudNote.sourceVersion(item)
  }

  /// Returns the original bytes for the read-only Notes viewer. The caller must
  /// retain and recheck account, item, and lifecycle admission after this read.
  public func readCloudNote(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> Data {
    let note = try await readVersionedCloudNote(for: item, in: space, credential: credential)
    return note.encodedBytes
  }

  /// Returns the snapshot and the exact version accepted by the checked reader.
  public func readVersionedCloudNote(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> VersionedCloudNote {
    try Task.checkCancellation()
    let version = try VersionedCloudNote.sourceVersion(item)
    let (bytes, _) = try await download(
      for: item, in: space, credential: credential, version: version,
      validateContentType: Self.validateCloudNoteContentType)
    return try VersionedCloudNote(item: item, bytes: bytes, verifiedETag: version)
  }

  public func readPreparedCloudNote(
    _ request: URLRequest, for item: CloudItem
  ) async throws -> VersionedCloudNote {
    let version = try VersionedCloudNote.sourceVersion(item)
    guard let length = item.size else { throw TextEditorError.invalidSize }
    let (bytes, _) = try await receive(
      request, version: version, length: length, mimeType: nil, requireExactURL: true,
      validateContentType: Self.validateCloudNoteContentType)
    return try VersionedCloudNote(item: item, bytes: bytes, verifiedETag: version)
  }

  private static func validateCloudNoteContentType(_ mimeType: String?) throws {
    guard let mimeType else { return }
    let mediaType = mimeType.prefix { $0 != ";" }
      .trimmingCharacters(in: .whitespaces).lowercased()
    guard ["application/json", "application/octet-stream", "text/plain"].contains(mediaType)
    else { throw TextEditorError.notEditable }
  }

  private func download(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    version: String, mimeType: String? = nil,
    validateContentType: @escaping @Sendable (String?) throws -> Void
  ) async throws -> (Data, String?) {
    guard let length = item.size else { throw TextEditorError.invalidSize }
    let request = try await client.checkedDownloadRequest(
      for: item, in: space, credential: credential)
    return try await receive(
      request, version: version, length: length, mimeType: mimeType, requireExactURL: false,
      validateContentType: validateContentType)
  }

  private func receive(
    _ request: URLRequest, version: String, length: Int64, mimeType: String?,
    requireExactURL: Bool, validateContentType: @escaping @Sendable (String?) throws -> Void
  ) async throws -> (Data, String?) {
    let source = try FileDownloader.validateRequest(
      request, expectedETag: version, expectedLength: length)
    try Task.checkCancellation()
    let buffer = TextDownloadBuffer(
      source: source, version: version, length: length, mimeType: mimeType,
      requireExactURL: requireExactURL, validateContentType: validateContentType)
    do {
      try await transport.receive(
        request,
        validate: { try await buffer.accept($0) },
        consume: { try await buffer.append($0) })
      try Task.checkCancellation()
      return try await buffer.finish()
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
  private let source: URL
  private let version: String
  private let length: Int64
  private let requireExactURL: Bool
  private let validateContentType: @Sendable (String?) throws -> Void
  private var mimeType: String?
  private var state = State.awaitingResponse
  private var bytes = Data()

  init(
    source: URL, version: String, length: Int64, mimeType: String?, requireExactURL: Bool,
    validateContentType: @escaping @Sendable (String?) throws -> Void
  ) {
    self.source = source
    self.version = version
    self.length = length
    self.requireExactURL = requireExactURL
    self.mimeType = mimeType
    self.validateContentType = validateContentType
  }

  func accept(_ metadata: FileDownloadMetadata) throws {
    do {
      guard state == .awaitingResponse,
        !requireExactURL
          || metadata.url.absoluteString.utf8.elementsEqual(source.absoluteString.utf8)
      else { throw FileDownloadError.invalidResponse }
      try FileDownloader.validate(
        metadata, source: source, expectedETag: version, expectedLength: length)
      mimeType = try metadata.header("Content-Type") ?? mimeType
      try validateContentType(mimeType)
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

  func finish() throws -> (Data, String?) {
    defer { discard() }
    try Task.checkCancellation()
    guard state == .accepted else { throw FileDownloadError.invalidResponse }
    guard Int64(bytes.count) == length else { throw FileDownloadError.sizeMismatch }
    return (bytes, mimeType)
  }

  func discard() {
    state = .closed
    bytes = Data()
  }
}
