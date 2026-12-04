import Foundation

private final class RefuseGuestPermissionMutationRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

public struct GuestPermissionMutationTransport: HTTPTransport {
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
    try GuestPermissionMutationPolicy.admit(request, server: server)
    guard maximumResponseBytes > 0,
      maximumResponseBytes <= GuestPermissionMutationResponse.maximumBytes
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
      configuration: configuration, delegate: RefuseGuestPermissionMutationRedirects(),
      delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse,
        http.url?.absoluteString.utf8.elementsEqual(request.url!.absoluteString.utf8) == true
      else { throw CloudError.invalidResponse }
      guard http.value(forHTTPHeaderField: "Content-Range") == nil else {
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
    } catch { throw CloudError.network }
  }
}
