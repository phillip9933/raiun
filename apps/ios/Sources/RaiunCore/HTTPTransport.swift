import Foundation

public struct HTTPResponse: Sendable {
  public let status: Int
  public let body: Data
  public let contentRange: String?
  public init(status: Int, body: Data, contentRange: String? = nil) {
    self.status = status
    self.body = body
    self.contentRange = contentRange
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
    guard let url = request.url, maximumResponseBytes > 0 else { throw CloudError.invalidEndpoint }
    try EndpointPolicy.validate(url, allowQuery: true)
    try Task.checkCancellation()
    // Explicit invalidation releases URLSession's retained delegate and cancels an unread body.
    let session = makeSession()
    defer { session.invalidateAndCancel() }
    return try await Self.receive(request, using: session, maximumResponseBytes: maximumResponseBytes)
  }

  static func receive(
    _ request: URLRequest, using session: URLSession, maximumResponseBytes: Int
  ) async throws -> HTTPResponse {
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
      let contentRange = http.value(forHTTPHeaderField: "Content-Range")
      try HTTPResponse.validateContentRange(contentRange)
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
      return HTTPResponse(status: http.statusCode, body: body, contentRange: contentRange)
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
