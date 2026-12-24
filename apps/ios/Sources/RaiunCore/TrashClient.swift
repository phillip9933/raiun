import Foundation

/// Absence of a marker in trash metadata does not prove ordinary content.
public enum TrashEncryptionEvidence: Hashable, Sendable { case unknown, encrypted }

/// Read-only server metadata, not an actionable CloudItem or a restore destination.
public struct TrashEntry: Sendable {
  public let accountID: String
  public let spaceID: String
  public let id: String
  public let name: String
  public let originalPath: String?
  public let isFolder: Bool
  public let deletedAt: Date?
  public let size: Int64?
  public let encryption: TrashEncryptionEvidence
  // A regular trash row must carry its own file length, original leaf, path and deletion time.
  var restoreFileEvidence = false
}

public struct TrashListing: Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let entries: [TrashEntry]
}

public enum TrashInventoryError: Error, Equatable, Sendable, LocalizedError {
  case unavailableSpace, unsupported, listingTooLarge

  public var errorDescription: String? {
    switch self {
    case .unavailableSpace: "This Space changed or is no longer available. Refresh Spaces."
    case .unsupported: "This Space does not provide a deleted-file inventory."
    case .listingTooLarge: "This deleted-file list is too large to read safely."
    }
  }
}

/// Lists one freshly discovered account-owned Space. Permanent deletion uses TrashPurgeClient.
public struct TrashClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func inventory(in space: CloudSpace, credential: AccessCredential) async throws
    -> TrashListing
  {
    try Task.checkCancellation()
    let endpoint = try TrashEndpoint(account: account, space: space)
    let spaces = try await OpenCloudClient(account: account, transport: transport)
      .listSpaces(credential: credential)
    try Task.checkCancellation()
    guard
      spaces.filter({
        TrashEndpoint.exactPath($0.davRoot) == TrashEndpoint.exactPath(space.davRoot)
      }).count == 1,
      let current = spaces.first(where: {
        $0.id.utf8.elementsEqual(space.id.utf8)
          && $0.rootItemID.utf8.elementsEqual(space.rootItemID.utf8)
          && TrashEndpoint.exactPath($0.davRoot) == TrashEndpoint.exactPath(space.davRoot)
      })
    else { throw TrashInventoryError.unavailableSpace }
    guard !current.name.isEmpty, current.name.utf8.count <= 4_096,
      !current.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
    var request = URLRequest(url: endpoint.url)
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
        request, maximumResponseBytes: TrashMultistatus.maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= TrashMultistatus.maximumBytes else {
      throw CloudError.responseTooLarge
    }
    guard response.contentRange == nil, response.link == nil else {
      throw CloudError.invalidResponse
    }
    if [404, 405, 501].contains(response.status) { throw TrashInventoryError.unsupported }
    guard response.status == 207 else { throw CloudError.http(response.status) }
    let entries = try TrashMultistatus.parse(response.body, endpoint: endpoint)
    return TrashListing(accountID: account.id, space: current, entries: entries)
  }

  private static let properties = """
    <?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop><oc:trashbin-original-filename/><oc:trashbin-original-location/><oc:trashbin-delete-datetime/><d:resourcetype/><d:getcontentlength/><oc:size/><d:getcontenttype/><v:integrity-id/></d:prop></d:propfind>
    """
}
