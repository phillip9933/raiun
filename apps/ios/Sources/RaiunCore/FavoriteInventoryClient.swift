import Foundation

/// Optional, indexed REPORT values for presentation and sorting.
public struct FavoriteSortMetadata: Sendable {
  public let modifiedAt: Date?
  public let createdAt: Date?
  public let byteCount: Int64?
  public let contentType: String?
}

/// Resolve this locator through ordinary listings before displaying authoritative item actions.
public struct FavoriteLocator: Hashable, Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let resourceID: String
  public let url: URL
  public let sortMetadata: FavoriteSortMetadata?

  init(
    accountID: String, space: CloudSpace, resourceID: String, url: URL,
    sortMetadata: FavoriteSortMetadata? = nil
  ) {
    self.accountID = accountID
    self.space = space
    self.resourceID = resourceID
    self.url = url
    self.sortMetadata = sortMetadata
  }

  #if DEBUG
    // DEV-LIMIT(IOS-010): Populate the Favorites layout without an inventory request.
    public static func layoutFixture(
      accountID: String, space: CloudSpace, item: CloudItem
    ) -> FavoriteLocator {
      FavoriteLocator(
        accountID: accountID, space: space, resourceID: item.id, url: item.url,
        sortMetadata: FavoriteSortMetadata(
          modifiedAt: item.modifiedAt, createdAt: nil, byteCount: item.size,
          contentType: nil))
    }
  #endif

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.identity == rhs.identity
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(identity)
  }

  // String equality folds canonically equivalent Unicode. Opaque server IDs
  // and admitted paths retain their original UTF-8 identity instead.
  private var identity: [Data] {
    [
      accountID, space.id, space.rootItemID, space.name, space.davRoot.absoluteString,
      resourceID, url.absoluteString,
    ].map { Data($0.utf8) }
  }
}

/// Created only after the entire response passes completeness and admission checks.
/// It describes this response, not future server state or a server-atomic snapshot.
public struct FavoriteSnapshot: Sendable {
  public let accountID: String
  public let server: URL
  public let spaces: [CloudSpace]
  public let locators: [FavoriteLocator]
}

public enum FavoriteInventoryError: Error, Equatable, Sendable, LocalizedError {
  case incompleteResponse, unsupportedLocation

  public var errorDescription: String? {
    switch self {
    case .incompleteResponse:
      "Favorites could not be fully refreshed. Try again."
    case .unsupportedLocation:
      "Some favorite locations cannot be checked by this version of Raiun."
    }
  }
}

public struct FavoriteInventoryClient: Sendable {
  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func snapshot(credential: AccessCredential) async throws -> FavoriteSnapshot {
    try Task.checkCancellation()
    guard !account.id.isEmpty else { throw CloudError.invalidEndpoint }
    guard
      try await SearchClient(account: account, transport: transport).capability(
        credential: credential)
    else { throw SearchError.unsupported }
    try Task.checkCancellation()
    let spaces = try await OpenCloudClient(account: account, transport: transport)
      .listSpaces(credential: credential)
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: account.server)
    try SearchReportParser.validateSpaces(spaces, policy: policy)
    let endpoint = account.server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true)
    var request = URLRequest(url: endpoint)
    try policy.sameOrigin(endpoint)
    request.httpMethod = "REPORT"
    request.httpBody = Data(Self.report.utf8)
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    let response: HTTPResponse
    do {
      try Task.checkCancellation()
      response = try await transport.send(
        request, maximumResponseBytes: FavoriteInventoryParser.maximumBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.status == 207 else { throw CloudError.http(response.status) }
    return try FavoriteInventoryParser.parse(
      response, account: account, spaces: spaces, endpoint: endpoint)
  }

  private static let report = """
    <oc:search-files xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop><oc:fileid/></d:prop><oc:search><oc:pattern>is:favorite</oc:pattern><oc:limit>100001</oc:limit></oc:search></oc:search-files>
    """
}
