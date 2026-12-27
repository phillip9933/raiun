import Foundation

/// An exact checked download for an explicit share, held in memory until handing it to UIKit.
public struct OrdinaryFileCopy: Sendable {
  public let name: String
  public let bytes: Data

  fileprivate init(name: String, bytes: Data) {
    self.name = name
    self.bytes = bytes
  }
}

public struct OrdinaryFileCopyReader: Sendable {
  public static let maximumBytes = 16 * 1_024 * 1_024

  private let client: OpenCloudClient
  private let transport: any FileDownloadTransport

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    transport: any FileDownloadTransport = URLSessionFileDownloadTransport()
  ) {
    client = OpenCloudClient(account: account, transport: metadataTransport)
    self.transport = transport
  }

  public static func validateSource(_ item: CloudItem) throws {
    _ = try versionAndLength(item)
  }

  public static func validateName(_ name: String) throws {
    guard name.utf8.count <= 255 else { throw CloudError.invalidName }
    try EndpointPolicy.validateName(name)
  }

  /// The user explicitly requested a preview. Bracket the exact GET with fresh version checks.
  public func preview(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    expectedParentID: String, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> NativeFilePreview {
    guard NativeFilePreview.supports(item, in: space), !expectedParentID.isEmpty else {
      throw FileDownloadError.invalidRequest
    }
    return try await readForPreview(
      item, in: space, credential: credential, expectedParentID: expectedParentID,
      requireCurrent: requireCurrent
    ) { try NativeFilePreview.decode($0, for: item) }
  }

  /// Recheck the source and reselect exactly one regular member before returning any bytes.
  public func extract(
    _ member: ArchiveMember, for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential,
    expectedParentID: String, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> Data {
    guard NativeFilePreview.supportsArchive(item, in: space), !expectedParentID.isEmpty else {
      throw FileDownloadError.invalidRequest
    }
    try ArchiveCatalog.validateSelection(member)
    return try await readForPreview(
      item, in: space, credential: credential, expectedParentID: expectedParentID,
      requireCurrent: requireCurrent
    ) { bytes in
      try ArchiveCatalog.extract(
        member, from: bytes, extension: item.url.pathExtension, fileName: item.name)
    }
  }

  private func readForPreview<Result>(
    _ item: CloudItem, in space: CloudSpace, credential: AccessCredential, expectedParentID: String,
    requireCurrent: @escaping @Sendable () async throws -> Void, decode: (Data) throws -> Result
  ) async throws -> Result {
    let copy = try await read(
      for: item, in: space, credential: credential, expectedParentID: expectedParentID,
      requireCurrent: requireCurrent)
    let scoped = client.scoped(to: requireCurrent, requireExactResponseURL: true)
    _ = try await scoped.checkedDownloadRequest(
      for: item, in: space, credential: credential, expectedParentID: expectedParentID)
    try await requireCurrent()
    try Task.checkCancellation()
    let result = try decode(copy.bytes)
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    return result
  }

  public func read(
    for item: CloudItem, in space: CloudSpace, credential: AccessCredential,
    expectedParentID: String? = nil, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> OrdinaryFileCopy {
    let (version, length) = try Self.versionAndLength(item)
    try await requireCurrent()
    try Task.checkCancellation()
    let reader =
      expectedParentID == nil
      ? client : client.scoped(to: requireCurrent, requireExactResponseURL: true)
    if let expectedParentID {
      let children = try await reader.bulkMutationFolder(
        item.url.deletingLastPathComponent(), expectedID: expectedParentID,
        space: space, credential: credential)
      guard
        children.contains(where: {
          !$0.isFolder && !$0.isEncryptedBoundary
            && $0.id.utf8.elementsEqual(item.id.utf8)
            && $0.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8)
            && $0.name.utf8.elementsEqual(item.name.utf8)
            && $0.etag?.utf8.elementsEqual(version.utf8) == true && $0.size == length
        })
      else { throw CloudError.preconditionRequired }
    }
    let request = try await reader.checkedDownloadRequest(
      for: item, in: space, credential: credential, expectedParentID: expectedParentID)
    try await requireCurrent()
    try Task.checkCancellation()
    let originalURL = try FileDownloader.validateRequest(
      request, expectedETag: version, expectedLength: length)
    let buffer = OrdinaryCopyBuffer(length: length)
    do {
      try await transport.receive(
        request,
        validate: { metadata in
          do {
            try await requireCurrent()
            try FileDownloader.validate(
              metadata, source: originalURL, expectedETag: version, expectedLength: length)
            try await buffer.accept()
          } catch {
            await buffer.discard()
            throw error
          }
        },
        consume: { chunk in
          do {
            try await requireCurrent()
            try await buffer.append(chunk)
          } catch {
            await buffer.discard()
            throw error
          }
        })
      try await requireCurrent()
      try Task.checkCancellation()
      let bytes = try await buffer.finish()
      return OrdinaryFileCopy(name: item.name, bytes: bytes)
    } catch {
      await buffer.discard()
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let failure = error as? FileDownloadError { throw failure }
      if let failure = error as? CloudError { throw failure }
      throw CloudError.network
    }
  }

  private static func versionAndLength(_ item: CloudItem) throws -> (String, Int64) {
    guard !item.isFolder, !item.isEncryptedBoundary, let length = item.size, length >= 0 else {
      throw FileDownloadError.invalidRequest
    }
    guard length <= Int64(maximumBytes) else { throw CloudError.responseTooLarge }
    guard item.url.lastPathComponent.utf8.elementsEqual(item.name.utf8) else {
      throw CloudError.invalidName
    }
    try validateName(item.name)
    return (try OpenCloudClient.strongETag(item.etag), length)
  }
}

private actor OrdinaryCopyBuffer {
  private enum Phase { case waiting, receiving, closed }

  private let length: Int64
  private var phase = Phase.waiting
  private var bytes = Data()

  init(length: Int64) { self.length = length }

  func accept() throws {
    try Task.checkCancellation()
    guard phase == .waiting else { throw FileDownloadError.invalidResponse }
    phase = .receiving
  }

  func append(_ chunk: Data) throws {
    try Task.checkCancellation()
    guard phase == .receiving else { throw FileDownloadError.invalidResponse }
    guard Int64(chunk.count) <= length - Int64(bytes.count) else {
      throw FileDownloadError.sizeMismatch
    }
    bytes.append(chunk)
  }

  func finish() throws -> Data {
    defer { discard() }
    try Task.checkCancellation()
    guard phase == .receiving else { throw FileDownloadError.invalidResponse }
    guard Int64(bytes.count) == length else { throw FileDownloadError.sizeMismatch }
    return bytes
  }

  func discard() {
    phase = .closed
    bytes.removeAll(keepingCapacity: false)
  }
}
