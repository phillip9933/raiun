import Foundation

/// A narrow OCS action boundary. It does not relax generic DAV URL admission.
enum PublicLinkActionPolicy {
  private static let characters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
  static let route = "ocs/v2.php/apps/files_sharing/api/v1/shares"

  static func request(
    server: URL, shareID: String? = nil, fields: [String: String]? = nil,
    credential: AccessCredential
  ) throws -> URLRequest {
    _ = try EndpointPolicy(server: server)
    guard
      var parts = URLComponents(
        url: server.appendingPathComponent(route), resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    if let shareID { parts.percentEncodedPath += "/" + (try PublicLinkPolicy.encodedID(shareID)) }
    parts.percentEncodedQuery = "format=json"
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    var request = URLRequest(url: url)
    request.httpMethod = shareID == nil ? "POST" : "DELETE"
    request.httpBody = fields.map(form)
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    if fields != nil {
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    }
    try admit(request, server: server)
    return request
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    _ = try EndpointPolicy(server: server)
    guard let url = request.url,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", parts.host?.lowercased() == server.host?.lowercased(),
      (parts.port ?? 443) == (server.port ?? 443), parts.user == nil, parts.password == nil,
      parts.percentEncodedQuery == "format=json", parts.fragment == nil,
      request.httpBodyStream == nil,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "OCS-APIRequest") == "true",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil,
      let auth = request.value(forHTTPHeaderField: "Authorization"),
      auth.hasPrefix("Bearer ") || auth.hasPrefix("Basic "),
      auth.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }),
      auth.split(separator: " ", omittingEmptySubsequences: false).count == 2,
      auth.split(separator: " ").count == 2,
      let base = URLComponents(
        url: server.appendingPathComponent(route), resolvingAgainstBaseURL: false)?
        .percentEncodedPath
    else { throw CloudError.invalidEndpoint }
    let allowed: Set<String> = [
      "authorization", "ocs-apirequest", "accept", "cache-control", "x-requested-with",
      "x-request-id", "content-type",
    ]
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ allowed.contains($0.lowercased()) }) == true
    else { throw CloudError.invalidEndpoint }
    if request.httpMethod == "POST" {
      guard parts.percentEncodedPath.utf8.elementsEqual(base.utf8),
        request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
        let body = request.httpBody, body.count <= 32 * 1_024,
        let source = String(data: body, encoding: .utf8)
      else { throw CloudError.invalidEndpoint }
      try admitForm(source, body: body)
    } else if request.httpMethod == "DELETE" {
      let prefix = base + "/"
      guard request.httpBody == nil, request.value(forHTTPHeaderField: "Content-Type") == nil,
        parts.percentEncodedPath.utf8.starts(with: prefix.utf8)
      else { throw CloudError.invalidEndpoint }
      let encoded = String(parts.percentEncodedPath.dropFirst(prefix.count))
      guard !encoded.contains("/"), let decoded = encoded.removingPercentEncoding,
        let canonical = try? PublicLinkPolicy.encodedID(decoded),
        canonical.utf8.elementsEqual(encoded.utf8)
      else { throw CloudError.invalidEndpoint }
    } else {
      throw CloudError.invalidEndpoint
    }
  }

  private static func admitForm(_ source: String, body: Data) throws {
    var fields: [String: String] = [:]
    for pair in source.split(separator: "&", omittingEmptySubsequences: false) {
      let pieces = pair.split(separator: "=", omittingEmptySubsequences: false)
      guard pieces.count == 2, let key = String(pieces[0]).removingPercentEncoding,
        let value = String(pieces[1]).removingPercentEncoding, fields[key] == nil
      else { throw CloudError.invalidEndpoint }
      fields[key] = value
    }
    guard form(fields) == body,
      Set(fields.keys).isSubset(of: [
        "space", "shareType", "permissions", "password", "name", "expireDate",
      ]),
      fields["shareType"] == "3", fields["permissions"] == "1",
      let resource = fields["space"], PublicLinkPolicy.text(resource, maximum: 4_096),
      !resource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let password = fields["password"], PublicLinkPolicy.text(password, maximum: 4_096),
      !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PublicLinkPolicy.text(fields["name"] ?? "", maximum: 256)
    else { throw CloudError.invalidEndpoint }
    if let expiry = fields["expireDate"] {
      guard expiry.utf8.count == 10,
        expiry.utf8.enumerated().allSatisfy({
          [4, 7].contains($0.offset) ? $0.element == 45 : (48...57).contains($0.element)
        })
      else { throw CloudError.invalidEndpoint }
    }
  }

  static func form(_ fields: [String: String]) -> Data {
    Data(
      fields.keys.sorted().map {
        $0.addingPercentEncoding(withAllowedCharacters: characters)! + "="
          + fields[$0]!.addingPercentEncoding(withAllowedCharacters: characters)!
      }.joined(separator: "&").utf8)
  }
}

private final class RefusePublicLinkRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

public struct PublicLinkActionTransport: HTTPTransport {
  private let server: URL
  #if DEBUG
    private let testProtocolClasses: [AnyClass]
  #endif

  public init(server: URL) {
    self.server = server
    #if DEBUG
      testProtocolClasses = []
    #endif
  }

  #if DEBUG
    // DEV-LIMIT(IOS-003): Synthetic URLProtocol boundary tests; absent from Release.
    init(server: URL, testProtocolClass: AnyClass) {
      self.server = server
      testProtocolClasses = [testProtocolClass]
    }
  #endif

  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    try PublicLinkActionPolicy.admit(request, server: server)
    guard maximumResponseBytes > 0,
      maximumResponseBytes <= PublicLinkResponseParser.maximumBytes
    else {
      throw CloudError.invalidResponse
    }
    try Task.checkCancellation()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 90
    #if DEBUG
      if !testProtocolClasses.isEmpty { configuration.protocolClasses = testProtocolClasses }
    #endif
    let session = URLSession(
      configuration: configuration, delegate: RefusePublicLinkRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse,
        http.url?.absoluteString.utf8.elementsEqual(request.url!.absoluteString.utf8) == true
      else { throw CloudError.invalidResponse }
      guard response.expectedContentLength <= Int64(maximumResponseBytes) else {
        throw CloudError.responseTooLarge
      }
      var body = Data()
      for try await byte in bytes {
        if body.count.isMultiple(of: 4_096) { try Task.checkCancellation() }
        guard body.count < maximumResponseBytes else { throw CloudError.responseTooLarge }
        body.append(byte)
      }
      try Task.checkCancellation()
      return HTTPResponse(status: http.statusCode, body: body)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch { throw CloudError.network }
  }
}
