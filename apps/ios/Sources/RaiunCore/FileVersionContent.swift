import Foundation

public enum FileVersionContentError: Error, Equatable, Sendable {
  case staleSelection, unverifiableRevision
}

/// Metadata admission only, not current account authority or a verified body.
/// The future downloader must check the exact version and byte count again.
public struct FileVersionContentPlan: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let item: CloudItem
  public let version: RemoteFileVersion
  public let expectedETag: String
  public let expectedLength: Int64
  private let url: URL

  fileprivate init(
    listing: FileVersionListing, version: RemoteFileVersion, etag: String, length: Int64, url: URL
  ) {
    accountID = listing.accountID
    space = listing.space
    item = listing.item
    self.version = version
    expectedETag = etag
    expectedLength = length
    self.url = url
  }

  /// No credential is retained by the plan. Recheck caller admission before use.
  public func downloadRequest(credential: AccessCredential) throws -> URLRequest {
    try Task.checkCancellation()
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(expectedETag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    return request
  }
}

/// Prepares a conditional historical GET; never downloads or restores content.
public struct FileVersionContentClient: Sendable {
  private let account: CloudAccount
  private let inventory: FileVersionsClient
  private let headTransport: any FileDownloadTransport

  public init(
    account: CloudAccount, inventoryTransport: any HTTPTransport = URLSessionTransport(),
    headTransport: any FileDownloadTransport = URLSessionFileDownloadTransport()
  ) {
    self.account = account
    inventory = FileVersionsClient(account: account, transport: inventoryTransport)
    self.headTransport = headTransport
  }

  public func prepare(
    _ selection: RemoteFileVersion, from captured: FileVersionListing,
    credential: AccessCredential
  ) async throws -> FileVersionContentPlan {
    try Task.checkCancellation()
    guard captured.accountID.utf8.elementsEqual(account.id.utf8),
      captured.versions.filter({ Self.sameRevision($0, selection) }).count == 1
    else { throw FileVersionContentError.staleSelection }
    let (item, space) = (captured.item, captured.space)
    let endpoint = try FileVersionsEndpoint(account: account, item: item, space: space)
    let url = try endpoint.revisionURL(selection.id)
    guard let length = selection.size, length >= 0,
      let tag = try? OpenCloudClient.strongETag(selection.etag)
    else { throw FileVersionContentError.unverifiableRevision }
    let listing = try await inventory.list(for: item, in: space, credential: credential)
    try Task.checkCancellation()
    let matches = listing.versions.filter { $0.id.utf8.elementsEqual(selection.id.utf8) }
    guard matches.count == 1, let current = matches.first,
      Self.sameRevision(current, selection)
    else { throw FileVersionContentError.staleSelection }
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue(tag, forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let admission = VersionHeadAdmission(url: url, etag: tag, length: length)
    do {
      try await headTransport.receive(
        request, validate: { try await admission.accept($0) },
        consume: { _ in try await admission.rejectBody() })
      try await admission.finish()
    } catch {
      await admission.close()
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      if let error = error as? CloudError { throw error }
      if let error = error as? FileDownloadError { throw error }
      throw CloudError.network
    }
    try Task.checkCancellation()
    return FileVersionContentPlan(
      listing: listing, version: current, etag: tag, length: length, url: url)
  }

  private static func sameRevision(_ lhs: RemoteFileVersion, _ rhs: RemoteFileVersion) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.size == rhs.size
      && lhs.modifiedAt == rhs.modifiedAt
      && lhs.etag.map({ Data($0.utf8) }) == rhs.etag.map({ Data($0.utf8) })
  }
}

actor VersionHeadAdmission {
  private enum State { case awaitingResponse, accepted, closed }
  private var state = State.awaitingResponse
  private let url: URL
  private let etag: String
  private let length: Int64

  init(url: URL, etag: String, length: Int64) {
    self.url = url
    self.etag = etag
    self.length = length
  }

  func accept(_ metadata: FileDownloadMetadata) throws {
    do {
      guard state == .awaitingResponse else { throw FileDownloadError.invalidResponse }
      try FileDownloader.validate(metadata, source: url, expectedETag: etag, expectedLength: length)
      guard metadata.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else {
        throw FileDownloadError.invalidResponse
      }
      guard try metadata.header("Content-Length") != nil else {
        throw FileDownloadError.sizeMismatch
      }
      state = .accepted
    } catch {
      close()
      throw error
    }
  }

  func rejectBody() throws {
    close()
    throw FileDownloadError.invalidResponse
  }

  func finish() throws {
    defer { close() }
    try Task.checkCancellation()
    guard state == .accepted else { throw FileDownloadError.invalidResponse }
  }

  func close() { state = .closed }
}
