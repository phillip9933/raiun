import Foundation

public enum ServerConnectionResult: Equatable, Sendable {
  case reachable
  case responded(statusCode: Int)
  case failed
}

/// An explicit, credential-free reachability check. It does not verify account access.
public struct ServerConnectionProbe: Sendable {
  static let maximumResponseBytes = 64 * 1_024
  private let server: URL
  private let transport: any HTTPTransport

  public init(server: URL, transport: any HTTPTransport = URLSessionTransport()) {
    self.server = server
    self.transport = transport
  }

  public func check(
    authority: @Sendable () async throws -> Void = {}
  ) async throws -> ServerConnectionResult {
    try Task.checkCancellation()
    try await authority()
    let request: URLRequest
    do {
      let policy = try EndpointPolicy(server: server)
      let endpoint = server.appendingPathComponent("status.php")
      try policy.sameOrigin(endpoint)
      var value = URLRequest(
        url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
      value.httpMethod = "GET"
      value.httpShouldHandleCookies = false
      value.setValue("application/json", forHTTPHeaderField: "Accept")
      value.setValue("no-store", forHTTPHeaderField: "Cache-Control")
      request = value
    } catch { return .failed }
    try Task.checkCancellation()
    try await authority()
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch {
      try Task.checkCancellation()
      try await authority()
      return .failed
    }
    try Task.checkCancellation()
    try await authority()
    guard (200...599).contains(response.status), response.status != 206,
      response.body.count <= Self.maximumResponseBytes, response.contentRange == nil,
      let requestURL = request.url,
      response.url?.absoluteString.utf8.elementsEqual(requestURL.absoluteString.utf8) == true
    else { return .failed }
    guard (200..<300).contains(response.status) else {
      return .responded(statusCode: response.status)
    }
    return .reachable
  }
}
