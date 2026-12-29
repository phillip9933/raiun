import Foundation

#if canImport(Network)
  import Network
#endif

/// Canonical file reads and status checks. File changes also need an exact operation scope.
public struct WiFiRouteReadTransport: HTTPTransport {
  private let route: WiFiServerRoute
  private let requireAccount: @Sendable () async throws -> Void
  private let requireWiFi: @Sendable () async throws -> Void

  public init(
    route: WiFiServerRoute, requireAccount: @escaping @Sendable () async throws -> Void,
    requireWiFi: @escaping @Sendable () async throws -> Void
  ) {
    self.route = route
    self.requireAccount = requireAccount
    self.requireWiFi = requireWiFi
  }

  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    guard let method = request.httpMethod, ["GET", "HEAD", "PROPFIND", "REPORT"].contains(method)
    else { throw CloudError.invalidEndpoint }
    return try await sendScoped(request, maximumResponseBytes: maximumResponseBytes)
  }

  func sendOrdinaryFileChange(_ request: URLRequest, maximumResponseBytes: Int) async throws
    -> HTTPResponse
  {
    guard let method = request.httpMethod, ["MKCOL", "DELETE", "MOVE", "COPY"].contains(method)
    else { throw CloudError.invalidEndpoint }
    return try await sendScoped(request, maximumResponseBytes: maximumResponseBytes)
  }

  private func sendScoped(_ request: URLRequest, maximumResponseBytes: Int) async throws
    -> HTTPResponse
  {
    try await withSession(request, resourceTimeout: 90) { session, tunnel in
      let response = try await URLSessionTransport.send(
        request, over: session, maximumResponseBytes: maximumResponseBytes)
      guard await tunnel.wasEstablished, Self.isExactResponse(response.url, for: request),
        !(300..<400).contains(response.status)
      else { throw CloudError.invalidResponse }
      return response
    }
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    guard request.httpMethod == "GET" else { throw CloudError.invalidEndpoint }
    try await withSession(request, resourceTimeout: 3_600) { session, tunnel in
      try await URLSessionFileDownloadTransport.receive(
        request, over: session,
        validate: { metadata in
          guard await tunnel.wasEstablished, Self.isExactResponse(metadata.url, for: request),
            !(300..<400).contains(metadata.status)
          else { throw CloudError.invalidResponse }
          try await requireAccount()
          try await validate(metadata)
        },
        consume: { bytes in
          try await requireAccount()
          try await consume(bytes)
        })
    }
  }

  func uploadOrdinaryFile(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    let validated = try UploadRequest(request)
    guard validated.createOnly else { throw FileUploadError.invalidRequest }
    return try await withTunnel(request) { proxy, tunnel in
      let configuration = URLSessionTransport.ephemeralConfiguration()
      configuration.proxyConfigurations = [proxy]
      configuration.httpMaximumConnectionsPerHost = 1
      configuration.allowsCellularAccess = false
      let writer = URLSessionFileUploadTransport(
        singleUseAdmission: {
          try await requireAccount()
          try await requireWiFi()
          try Task.checkCancellation()
        },
        routedConfiguration: configuration)
      let response = try await writer.upload(
        request, from: source, maximumResponseBytes: maximumResponseBytes,
        start: start, progress: progress)
      guard await tunnel.wasEstablished, Self.isExactResponse(response.url, for: request)
      else { throw CloudError.invalidResponse }
      return response
    }
  }

  private func withSession<Value>(
    _ request: URLRequest, resourceTimeout: TimeInterval,
    operation: (URLSession, WiFiRouteTunnel) async throws -> Value
  ) async throws -> Value {
    try await withTunnel(request) { proxy, tunnel in
      let configuration = URLSessionTransport.ephemeralConfiguration()
      configuration.proxyConfigurations = [proxy]
      configuration.httpMaximumConnectionsPerHost = 1
      configuration.timeoutIntervalForResource = resourceTimeout
      configuration.allowsCellularAccess = false
      let session = URLSession(
        configuration: configuration, delegate: WiFiRouteRedirectDelegate(), delegateQueue: nil)
      defer { session.invalidateAndCancel() }
      return try await operation(session, tunnel)
    }
  }

  func withClientCertificateConfiguration<Value: Sendable>(
    _ request: URLRequest, resourceTimeout: TimeInterval,
    operation: (URLSessionConfiguration, ClientCertificateWiFiRoute) async throws -> Value
  ) async throws -> Value {
    guard let method = request.httpMethod, ["GET", "PROPFIND", "REPORT"].contains(method)
    else { throw CloudError.invalidEndpoint }
    return try await withTunnel(request) { proxy, tunnel in
      guard let port = await tunnel.proxyPort else { throw CloudError.invalidEndpoint }
      let authority = ClientCertificateWiFiRoute(port: port) {
        try await requireAccount()
        try await requireWiFi()
        guard await tunnel.wasEstablished else { throw CloudError.invalidEndpoint }
        try Task.checkCancellation()
      }
      let configuration = URLSessionTransport.ephemeralConfiguration()
      configuration.proxyConfigurations = [proxy]
      configuration.httpMaximumConnectionsPerHost = 1
      configuration.timeoutIntervalForResource = resourceTimeout
      configuration.allowsCellularAccess = false
      return try await operation(configuration, authority)
    }
  }

  private func withTunnel<Value>(
    _ request: URLRequest,
    operation: (ProxyConfiguration, WiFiRouteTunnel) async throws -> Value
  ) async throws -> Value {
    guard let url = request.url,
      request.value(forHTTPHeaderField: "Host") == nil,
      request.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
      request.value(forHTTPHeaderField: "Cookie") == nil
    else { throw CloudError.invalidEndpoint }
    try route.requireCanonicalRequest(url)
    try Task.checkCancellation()
    try await requireAccount()
    try await requireWiFi()
    let tunnel: WiFiRouteTunnel
    do {
      tunnel = try WiFiRouteTunnel(
        route: route, request: request, requireAccount: requireAccount, requireWiFi: requireWiFi)
    } catch { throw CloudError.network }
    do {
      let result = try await withTaskCancellationHandler {
        let proxy = try await tunnel.start()
        try Task.checkCancellation()
        try await requireAccount()
        try await requireWiFi()
        let result = try await operation(proxy, tunnel)
        try await requireAccount()
        try await requireWiFi()
        try Task.checkCancellation()
        return result
      } onCancel: {
        Task { await tunnel.close() }
      }
      await tunnel.close()
      return result
    } catch {
      await tunnel.close()
      throw error
    }
  }

  private static func isExactResponse(_ url: URL?, for request: URLRequest) -> Bool {
    guard let url, let expected = request.url else { return false }
    return url.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8)
  }
}

private final class WiFiRouteRedirectDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
