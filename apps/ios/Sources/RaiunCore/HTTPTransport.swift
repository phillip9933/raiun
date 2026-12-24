import Foundation

/// Per-request network routing applied by a client that owns an explicit transfer policy.
public enum HTTPNetworkPolicy: Equatable, Sendable {
  case standard
  case unmeteredOnly
  case unmeteredUnconstrained

  func apply(to request: inout URLRequest) {
    guard self != .standard else { return }
    request.allowsCellularAccess = false
    #if canImport(Darwin)
      request.allowsExpensiveNetworkAccess = false
      if self == .unmeteredUnconstrained { request.allowsConstrainedNetworkAccess = false }
    #endif
  }
}

public struct HTTPResponse: Sendable {
  public let status: Int
  public let body: Data
  public let contentRange: String?
  public let url: URL?
  public let etag: String?
  public let contentEncoding: String?
  public let contentLength: String?
  public let link: String?

  public init(
    status: Int, body: Data, contentRange: String? = nil, url: URL? = nil,
    etag: String? = nil, contentEncoding: String? = nil, contentLength: String? = nil,
    link: String? = nil
  ) {
    self.status = status
    self.body = body
    self.contentRange = contentRange
    self.url = url
    self.etag = etag
    self.contentEncoding = contentEncoding
    self.contentLength = contentLength
    self.link = link
  }

  static func validateContentRange(_ value: String?) throws {
    guard let value else { return }
    guard value.utf8.count <= 256,
      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidResponse }
  }
}

public protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse
}

/// Rechecks the owner's admission around every request in a scoped operation.
struct ScopedReadTransport: HTTPTransport {
  let base: any HTTPTransport
  let requireCurrent: @Sendable () async throws -> Void
  var requireExactResponseURL = false

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    let response = try await base.send(request, maximumResponseBytes: maximumResponseBytes)
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
    if requireExactResponseURL {
      guard let target = request.url, let returned = response.url,
        target.absoluteString.utf8.elementsEqual(returned.absoluteString.utf8)
      else { throw CloudError.invalidResponse }
    }
    return response
  }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

/// No cookie store, credential store, disk cache, redirects or background session.
public struct URLSessionTransport: HTTPTransport {
  #if DEBUG
    private let testProtocolClasses: [AnyClass]
  #endif

  public init() {
    #if DEBUG
      testProtocolClasses = []
    #endif
  }

  #if DEBUG
    // DEV-LIMIT(IOS-003): Only tests supply URLProtocol fixtures; absent from Release.
    init(testProtocolClass: AnyClass) {
      testProtocolClasses = [testProtocolClass]
    }
  #endif

  var allowsNativeFileTransfers: Bool {
    #if DEBUG
      return testProtocolClasses.isEmpty
    #else
      return true
    #endif
  }

  static func ephemeralConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 90
    return configuration
  }

  private func makeSession() -> URLSession {
    let configuration = Self.ephemeralConfiguration()
    #if DEBUG
      if !testProtocolClasses.isEmpty { configuration.protocolClasses = testProtocolClasses }
    #endif
    return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
  }

  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    // Explicit invalidation releases URLSession's retained delegate and cancels an unread body.
    let session = makeSession()
    defer { session.invalidateAndCancel() }
    return try await Self.send(request, over: session, maximumResponseBytes: maximumResponseBytes)
  }

  static func send(
    _ request: URLRequest, over session: URLSession, maximumResponseBytes: Int
  ) async throws -> HTTPResponse {
    guard let url = request.url, maximumResponseBytes > 0 else { throw CloudError.invalidEndpoint }
    try EndpointPolicy.validate(url, allowQuery: true)
    try Task.checkCancellation()
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
      let contentRange = http.value(forHTTPHeaderField: "Content-Range")
      try HTTPResponse.validateContentRange(contentRange)
      // HEAD can advertise the length of the representation a GET would receive.
      if request.httpMethod != "HEAD", response.expectedContentLength > Int64(maximumResponseBytes)
      {
        throw CloudError.responseTooLarge
      }
      var body = Data()
      for try await byte in bytes {
        if body.count.isMultiple(of: 4_096) { try Task.checkCancellation() }
        guard body.count < maximumResponseBytes else { throw CloudError.responseTooLarge }
        body.append(byte)
      }
      try Task.checkCancellation()
      return HTTPResponse(
        status: http.statusCode, body: body, contentRange: contentRange, url: http.url,
        etag: http.value(forHTTPHeaderField: "ETag"),
        contentEncoding: http.value(forHTTPHeaderField: "Content-Encoding"),
        contentLength: http.value(forHTTPHeaderField: "Content-Length"),
        link: http.value(forHTTPHeaderField: "Link"))
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch {
      // Foundation errors can embed private URLs. Keep that context out of UI and logs.
      throw CloudError.network
    }
  }
}
