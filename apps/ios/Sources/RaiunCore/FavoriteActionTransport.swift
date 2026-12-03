import Foundation

/// A separate boundary for opaque Graph identifiers, including encoded slashes.
/// This policy never relaxes generic DAV URL validation.
enum FavoriteActionPolicy {
  private static let identifierCharacters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$")

  static func request(
    server: URL, resourceID: String, favorite: Bool,
    credential: AccessCredential, initiatorID: String
  ) throws -> URLRequest {
    _ = try EndpointPolicy(server: server)
    let identifier = try encodedID(resourceID)
    let path = server.appendingPathComponent(
      favorite ? "graph/v1.0/me/drive/items" : "graph/v1.0/me/drive/following")
    guard var parts = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
      throw CloudError.invalidEndpoint
    }
    parts.percentEncodedPath += "/" + identifier + (favorite ? "/follow" : "")
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    var request = URLRequest(url: url)
    request.httpMethod = favorite ? "POST" : "DELETE"
    if favorite { request.httpBody = Data() }
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(initiatorID, forHTTPHeaderField: "Initiator-ID")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    try admit(request, server: server)
    return request
  }

  static func admit(_ request: URLRequest, server: URL) throws {
    _ = try EndpointPolicy(server: server)
    guard let url = request.url,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", parts.host?.lowercased() == server.host?.lowercased(),
      (parts.port ?? 443) == (server.port ?? 443), parts.user == nil, parts.password == nil,
      parts.query == nil, parts.fragment == nil, request.httpBodyStream == nil,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      UUID(uuidString: request.value(forHTTPHeaderField: "Initiator-ID") ?? "") != nil,
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil,
      let authorization = request.value(forHTTPHeaderField: "Authorization"),
      authorization.hasPrefix("Bearer ") || authorization.hasPrefix("Basic "),
      authorization.utf8.allSatisfy({ $0 > 32 && $0 < 127 || $0 == 32 }),
      authorization.split(separator: " ", omittingEmptySubsequences: false).count == 2,
      authorization.split(separator: " ").count == 2
    else { throw CloudError.invalidEndpoint }
    let allowed: Set<String> = [
      "authorization", "accept", "initiator-id", "x-requested-with", "x-request-id",
      "cache-control",
    ]
    guard
      request.allHTTPHeaderFields?.keys.allSatisfy({ allowed.contains($0.lowercased()) }) == true
    else {
      throw CloudError.invalidEndpoint
    }
    let adding = request.httpMethod == "POST"
    guard adding || request.httpMethod == "DELETE",
      adding ? request.httpBody == Data() : request.httpBody == nil
    else { throw CloudError.invalidEndpoint }
    let path = server.appendingPathComponent(
      adding ? "graph/v1.0/me/drive/items" : "graph/v1.0/me/drive/following")
    guard let prefix = URLComponents(url: path, resolvingAgainstBaseURL: false)?.percentEncodedPath
    else {
      throw CloudError.invalidEndpoint
    }
    let expectedPrefix = prefix + "/"
    let suffix = adding ? "/follow" : ""
    guard parts.percentEncodedPath.hasPrefix(expectedPrefix),
      suffix.isEmpty || parts.percentEncodedPath.hasSuffix(suffix)
    else { throw CloudError.invalidEndpoint }
    let encoded = String(
      parts.percentEncodedPath.dropFirst(expectedPrefix.count).dropLast(suffix.count))
    guard !encoded.contains("/"), let decoded = encoded.removingPercentEncoding,
      try encodedID(decoded) == encoded
    else { throw CloudError.invalidEndpoint }
  }

  private static func encodedID(_ value: String) throws -> String {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      value.utf8.count <= 4_096, value != ".", value != "..", !value.contains("\\"),
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      let encoded = value.addingPercentEncoding(withAllowedCharacters: identifierCharacters)
    else { throw CloudError.invalidEndpoint }
    return encoded
  }
}

private final class RefuseFavoriteRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

/// Only canonical follow/unfollow requests for this server can reach Foundation.
/// Sessions are ephemeral; responses are streamed and no application retry occurs.
public struct FavoriteActionTransport: HTTPTransport {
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
    try FavoriteActionPolicy.admit(request, server: server)
    guard maximumResponseBytes > 0, maximumResponseBytes <= 64 * 1_024 else {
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
      configuration: configuration, delegate: RefuseFavoriteRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse, http.url == request.url else {
        throw CloudError.invalidResponse
      }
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
    } catch {
      throw CloudError.network
    }
  }
}
