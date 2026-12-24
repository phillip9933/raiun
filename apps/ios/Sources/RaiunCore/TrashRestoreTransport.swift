import Foundation

/// The exact response to an authenticated, bodyless trash MOVE.
public struct TrashRestoreMoveResponse: Sendable {
  public let url: URL
  public let status: Int
  public let fileID: String?
  public let etag: String?
  public let isEmpty: Bool

  public init(url: URL, status: Int, fileID: String?, etag: String?, isEmpty: Bool) {
    self.url = url
    self.status = status
    self.fileID = fileID
    self.etag = etag
    self.isEmpty = isEmpty
  }
}

public protocol TrashRestoreActionTransport: Sendable {
  func move(_ request: URLRequest) async throws -> TrashRestoreMoveResponse
}

public struct URLSessionTrashRestoreTransport: TrashRestoreActionTransport {
  public init() {}

  public func move(_ request: URLRequest) async throws -> TrashRestoreMoveResponse {
    guard let source = request.url, request.httpMethod == "MOVE",
      request.httpBody == nil, request.httpBodyStream == nil, !request.httpShouldHandleCookies,
      request.value(forHTTPHeaderField: "Overwrite") == "F",
      let header = request.value(forHTTPHeaderField: "Destination"),
      let target = URL(string: header), target.baseURL == nil
    else { throw CloudError.invalidEndpoint }
    try EndpointPolicy(server: source).sameOrigin(target)
    try Task.checkCancellation()
    let session = URLSession(
      configuration: URLSessionTransport.ephemeralConfiguration(),
      delegate: TrashRestoreRedirectPolicy(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse, let url = http.url,
      http.value(forHTTPHeaderField: "Content-Range") == nil,
      http.value(forHTTPHeaderField: "Location") == nil
    else { throw CloudError.invalidResponse }
    // Only a bodyless 201 can prove a successful dispatch. Never buffer error pages.
    var empty = false
    if http.statusCode == 201 {
      var reader = bytes.makeAsyncIterator()
      empty = try await reader.next() == nil
    }
    try Task.checkCancellation()
    return TrashRestoreMoveResponse(
      url: url, status: http.statusCode, fileID: http.value(forHTTPHeaderField: "OC-FileId"),
      etag: http.value(forHTTPHeaderField: "ETag"), isEmpty: empty)
  }
}

private final class TrashRestoreRedirectPolicy: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let trust =
      challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
    completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
  }
}
