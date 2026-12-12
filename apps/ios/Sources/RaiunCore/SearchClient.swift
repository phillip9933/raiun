import Foundation

/// A server search hit is a locator, never an actionable browser item. Resolve its
/// ordinary ancestors and recheck final identity/path before preview or mutation.
public struct SearchLocator: Hashable, Sendable {
  public let accountID: String
  public let space: CloudSpace
  public let resourceID: String
  public let url: URL
  public let name: String
  public let isFolder: Bool
  /// Optional server hints for refining the displayed search page only.
  public let listedFileType: CloudItem.ListedFileType?
  public let size: Int64?
  public let modifiedAt: Date?

  init(
    accountID: String, space: CloudSpace, resourceID: String, url: URL, name: String,
    isFolder: Bool, listedFileType: CloudItem.ListedFileType? = nil, size: Int64? = nil,
    modifiedAt: Date? = nil
  ) {
    self.accountID = accountID
    self.space = space
    self.resourceID = resourceID
    self.url = url
    self.name = name
    self.isFolder = isFolder
    self.listedFileType = listedFileType
    self.size = size
    self.modifiedAt = modifiedAt
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.accountID == rhs.accountID && lhs.space == rhs.space && lhs.resourceID == rhs.resourceID
      && lhs.url == rhs.url && lhs.name == rhs.name && lhs.isFolder == rhs.isFolder
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(accountID)
    hasher.combine(space)
    hasher.combine(resourceID)
    hasher.combine(url)
    hasher.combine(name)
    hasher.combine(isFolder)
  }
}

/// General search is capped and cannot establish inventory completeness or absence.
public struct SearchPage: Sendable {
  public let accountID: String
  public let pattern: String
  public let locators: [SearchLocator]
  public let isCapped: Bool
}

public enum SearchError: Error, Equatable, Sendable, LocalizedError {
  case unsupported, invalidPattern

  public var errorDescription: String? {
    switch self {
    case .unsupported: "This server does not support remote search."
    case .invalidPattern: "Enter a shorter search on one line."
    }
  }
}

public struct SearchClient: Sendable {
  public let account: CloudAccount
  private let transport: any HTTPTransport
  static let displayLimit = 50
  static let requestLimit = displayLimit + 1
  static let maximumPatternBytes = 4_096
  private static let maximumCapabilityBytes = 1_048_576

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  /// Discovers support using this account's authenticated OCS response.
  public func capability(credential: AccessCredential) async throws -> Bool {
    let policy = try EndpointPolicy(server: account.server)
    guard
      var parts = URLComponents(
        url: account.server.appendingPathComponent("ocs/v1.php/cloud/capabilities"),
        resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    parts.queryItems = [URLQueryItem(name: "format", value: "json")]
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    var request = try makeRequest(url, method: "GET", policy: policy, credential: credential)
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    let body = try await execute(request, expected: 200, maximumBytes: Self.maximumCapabilityBytes)
    let envelope: SearchCapabilityEnvelope
    do { envelope = try JSONDecoder().decode(SearchCapabilityEnvelope.self, from: body) } catch {
      throw CloudError.invalidResponse
    }
    try Task.checkCancellation()
    if let meta = envelope.ocs.meta, ![100, 200].contains(meta.statuscode) {
      throw CloudError.invalidResponse
    }
    let reports = envelope.ocs.data.capabilities.dav?.reports ?? []
    guard reports.count <= 128, reports.allSatisfy({ $0.utf8.count <= 128 }) else {
      throw CloudError.invalidResponse
    }
    return reports.contains("search-files")
  }

  /// Each search rediscovers support and account-owned Spaces; it never accepts
  /// caller-supplied roots. Callers cancel superseded tasks and retain prior state.
  public func search(pattern: String, credential: AccessCredential) async throws -> SearchPage {
    let normalized = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty, normalized.utf8.count <= Self.maximumPatternBytes,
      !normalized.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || $0.value == 0xFFFE || $0.value == 0xFFFF
      })
    else { throw SearchError.invalidPattern }
    try Task.checkCancellation()
    guard try await capability(credential: credential) else { throw SearchError.unsupported }
    try Task.checkCancellation()
    let spaces = try await OpenCloudClient(account: account, transport: transport)
      .listSpaces(credential: credential)
    try Task.checkCancellation()
    let policy = try EndpointPolicy(server: account.server)
    try SearchReportParser.validateSpaces(spaces, policy: policy)
    let endpoint = account.server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true)
    var request = try makeRequest(
      endpoint, method: "REPORT", policy: policy, credential: credential)
    request.setValue("application/xml", forHTTPHeaderField: "Accept")
    request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(Self.report(normalized).utf8)
    let body = try await execute(
      request, expected: 207, maximumBytes: SearchReportParser.maximumBytes)
    return try SearchReportParser.parse(
      body, account: account, spaces: spaces, endpoint: endpoint, pattern: normalized)
  }

  private func makeRequest(
    _ url: URL, method: String, policy: EndpointPolicy, credential: AccessCredential
  ) throws -> URLRequest {
    try policy.sameOrigin(url, allowQuery: method == "GET")
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    return request
  }

  private func execute(_ request: URLRequest, expected: Int, maximumBytes: Int) async throws -> Data
  {
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: maximumBytes)
    } catch is CancellationError { throw CancellationError() } catch let error as URLError
      where error.code == .cancelled
    { throw CancellationError() } catch let error as CloudError { throw error } catch {
      throw CloudError.network
    }
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == expected else { throw CloudError.http(response.status) }
    return response.body
  }

  private static func report(_ pattern: String) -> String {
    let escaped = pattern.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
    return """
      <?xml version="1.0" encoding="utf-8"?>
      <oc:search-files xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop><v:integrity-id/><oc:id/><oc:fileid/><oc:name/><d:resourcetype/><d:getcontenttype/><d:getcontentlength/><d:getlastmodified/></d:prop><oc:search><oc:pattern>\(escaped)</oc:pattern><oc:limit>\(requestLimit)</oc:limit></oc:search></oc:search-files>
      """
  }
}

private struct SearchCapabilityEnvelope: Decodable {
  let ocs: OCS
  struct OCS: Decodable {
    let meta: Meta?
    let data: CapabilityData
  }
  struct Meta: Decodable { let statuscode: Int }
  struct CapabilityData: Decodable { let capabilities: Capabilities }
  struct Capabilities: Decodable { let dav: DAV? }
  struct DAV: Decodable { let reports: [String]? }
}
