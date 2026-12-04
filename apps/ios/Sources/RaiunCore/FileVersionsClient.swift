import Foundation

/// Server-retained metadata only. A revision key grants no content or write authority.
public struct RemoteFileVersion: Sendable {
  public let id: String
  public let modifiedAt: Date?
  public let size: Int64?
  /// Raw metadata only; content admission separately requires an exact strong tag.
  public let etag: String?

  init(id: String, modifiedAt: Date?, size: Int64?, etag: String? = nil) {
    self.id = id
    self.modifiedAt = modifiedAt
    self.size = size
    self.etag = etag
  }
}

/// The file was freshly checked before listing; this is not an atomic ETag snapshot.
public struct FileVersionListing: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let item: CloudItem
  public let versions: [RemoteFileVersion]
}

public enum FileVersionsError: Error, Equatable, Sendable, LocalizedError {
  case unavailable, listingTooLarge

  public var errorDescription: String? {
    switch self {
    case .unavailable: "Version history is unavailable for this file."
    case .listingTooLarge: "This version history is too large to read safely."
    }
  }
}

/// Read-only history for a freshly hydrated ordinary file. No version URL is exposed.
public struct FileVersionsClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func list(for item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> FileVersionListing
  {
    try Task.checkCancellation()
    let endpoint = try FileVersionsEndpoint(account: account, item: item, space: space)
    let captured = try OpenCloudClient.strongETag(item.etag)
    guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size, size >= 0 else {
      throw CloudError.preconditionRequired
    }
    guard item.name.utf8.count <= 4_096 else { throw CloudError.invalidResponse }
    try EndpointPolicy.validateName(item.name)
    let locator = SearchLocator(
      accountID: account.id, space: space, resourceID: item.id, url: item.url,
      name: item.name, isFolder: false)
    let checked = try await SearchHydrator(account: account, transport: transport)
      .resolve(locator, credential: credential)
    try Task.checkCancellation()
    let current = try OpenCloudClient.strongETag(checked.item.etag)
    guard current.utf8.elementsEqual(captured.utf8), checked.item.size == item.size,
      checked.item.name.utf8.elementsEqual(item.name.utf8)
    else { throw CloudError.preconditionRequired }
    var request = URLRequest(url: endpoint.collection)
    request.httpMethod = "PROPFIND"
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("1", forHTTPHeaderField: "Depth")
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    request.httpBody = Data(Self.properties.utf8)
    let response: HTTPResponse
    do {
      try Task.checkCancellation()
      response = try await transport.send(
        request, maximumResponseBytes: FileVersionsMultistatus.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= FileVersionsMultistatus.maximumBytes else {
      throw CloudError.responseTooLarge
    }
    if [404, 405, 501].contains(response.status) { throw FileVersionsError.unavailable }
    guard response.status == 207 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil else { throw CloudError.invalidResponse }
    let versions = try FileVersionsMultistatus.parse(response.body, endpoint: endpoint)
    try Task.checkCancellation()
    return FileVersionListing(
      accountID: account.id, space: checked.space, item: checked.item, versions: versions)
  }

  private static let properties = """
    <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:getlastmodified/><d:getcontentlength/><d:getetag/><d:resourcetype/></d:prop></d:propfind>
    """
}
