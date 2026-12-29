import Foundation
import Synchronization

/// The imported identity belongs to one account browsing session and is kept only in memory.
public final class FileBrowsingClientCertificate: Sendable {
  private let scope: ClientCertificateProbeScope
  private let credential: Mutex<URLCredential?>

  public init(server: URL, pkcs12: Data, passphrase: String) throws {
    scope = try ClientCertificateProbeScope(server: server)
    credential = Mutex(
      try ClientCertificateProbe.importCredential(pkcs12: pkcs12, passphrase: passphrase))
  }

  public func revoke() { credential.withLock { $0 = nil } }

  /// Bounded status request without account credentials. Verify a real certificate challenge
  /// on the configured tunnel before admitting the paired connection.
  public func checkOnSelectedWiFi(
    _ route: WiFiRouteReadTransport,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> ServerConnectionResult {
    let server = scope.endpoint.server
    return try await ServerConnectionProbe(
      server: server,
      transport: PairedCertificateProbeTransport(
        certificate: self, server: server, route: route, requireCurrent: requireCurrent)
    ).check { try await requireCurrent() }
  }

  fileprivate func send(
    _ request: URLRequest, maximumResponseBytes: Int, expectedServer: URL,
    route: WiFiRouteReadTransport?,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> HTTPResponse {
    try await withSession(
      request, expectedServer: expectedServer, resourceTimeout: 90, route: route,
      requireCurrent: requireCurrent
    ) { session, delegate in
      let response = try await URLSessionTransport.send(
        request, over: session, maximumResponseBytes: maximumResponseBytes)
      try Self.validateResponse(
        status: response.status, url: response.url, request: request, delegate: delegate)
      return response
    }
  }

  fileprivate func receive(
    _ request: URLRequest, expectedServer: URL, route: WiFiRouteReadTransport?,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    try await withSession(
      request, expectedServer: expectedServer, resourceTimeout: 3_600, route: route,
      requireCurrent: requireCurrent
    ) { session, delegate in
      try await URLSessionFileDownloadTransport.receive(
        request, over: session,
        validate: { metadata in
          try Self.validateResponse(
            status: metadata.status, url: metadata.url, request: request, delegate: delegate)
          try await requireCurrent()
          try await validate(metadata)
        },
        consume: { chunk in
          try await requireCurrent()
          try await consume(chunk)
        })
    }
  }

  private func withSession<Value: Sendable>(
    _ request: URLRequest, expectedServer: URL, resourceTimeout: TimeInterval,
    route: WiFiRouteReadTransport?,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    operation: (URLSession, ClientCertificateProbeDelegate) async throws -> Value
  ) async throws -> Value {
    guard let url = request.url,
      scope.endpoint.server.absoluteString.utf8.elementsEqual(expectedServer.absoluteString.utf8)
    else { throw CloudError.invalidEndpoint }
    try scope.endpoint.sameOrigin(url, allowQuery: request.httpMethod == "GET")
    guard let identity = credential.withLock({ $0 }) else { throw CancellationError() }
    try await requireCurrent()

    if let route {
      return try await route.withClientCertificateConfiguration(
        request, resourceTimeout: resourceTimeout
      ) {
        configuration, tunnel in
        try await runSession(
          request, url: url, configuration: configuration, identity: identity, wiFiRoute: tunnel,
          requireCurrent: requireCurrent, operation: operation)
      }
    }

    guard scope.systemRouteIsDirect(to: url) else { throw CloudError.network }
    let configuration = URLSessionTransport.ephemeralConfiguration()
    configuration.httpMaximumConnectionsPerHost = 1
    configuration.timeoutIntervalForResource = resourceTimeout
    configuration.connectionProxyDictionary = [:]
    configuration.allowsCellularAccess = request.allowsCellularAccess
    return try await runSession(
      request, url: url, configuration: configuration, identity: identity, wiFiRoute: nil,
      requireCurrent: requireCurrent, operation: operation)
  }

  private func runSession<Value: Sendable>(
    _ request: URLRequest, url: URL, configuration: URLSessionConfiguration,
    identity: URLCredential, wiFiRoute: ClientCertificateWiFiRoute?,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    operation: (URLSession, ClientCertificateProbeDelegate) async throws -> Value
  ) async throws -> Value {
    let ticket = ClientCertificateProbeTicket()
    defer { ticket.invalidate() }
    let check: @MainActor @Sendable () throws -> Void = {
      try requireCurrent()
      guard self.credential.withLock({ $0 != nil }) else { throw CancellationError() }
    }
    let urlBytes = Array(url.absoluteString.utf8)
    let method = request.httpMethod
    let delegate = ClientCertificateProbeDelegate(
      scope: scope, credential: identity,
      requireCurrent: check, ticket: ticket, routeURL: url, wiFiRoute: wiFiRoute,
      requestMatcher: { candidate in
        candidate?.httpMethod == method
          && candidate?.url?.absoluteString.utf8.elementsEqual(urlBytes) == true
      })
    // A single task gets the identity. No redirect, connection reuse or retry through a new origin.
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    try await check()
    let response = try await operation(session, delegate)
    try await wiFiRoute?.requireEstablished()
    try await check()
    return response
  }

  private static func validateResponse(
    status: Int, url: URL?, request: URLRequest, delegate: ClientCertificateProbeDelegate
  ) throws {
    guard delegate.systemTrustAccepted, delegate.identityWasOffered, !delegate.challengeWasRefused,
      let requestURL = request.url, let url,
      url.absoluteString.utf8.elementsEqual(requestURL.absoluteString.utf8),
      !(300..<400).contains(status)
    else { throw CloudError.invalidResponse }
  }
}

private struct PairedCertificateProbeTransport: HTTPTransport {
  let certificate: FileBrowsingClientCertificate
  let server: URL
  let route: WiFiRouteReadTransport
  let requireCurrent: @MainActor @Sendable () throws -> Void

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    guard request.httpMethod == "GET",
      request.url?.absoluteString.utf8.elementsEqual(
        server.appendingPathComponent("status.php").absoluteString.utf8) == true,
      request.value(forHTTPHeaderField: "Authorization") == nil
    else { throw CloudError.invalidEndpoint }
    return try await certificate.send(
      request, maximumResponseBytes: maximumResponseBytes, expectedServer: server, route: route,
      requireCurrent: requireCurrent)
  }
}

/// Connection preferences apply to the expected methods and endpoints of an admitted file read.
public struct FileBrowsingConnectionTransport: HTTPTransport {
  private let server: URL
  private let disallowsCellular: Bool
  private let certificate: FileBrowsingClientCertificate?
  private let selectWiFiRoute: @Sendable () async throws -> WiFiRouteReadTransport?
  private let requireCurrent: @MainActor @Sendable () throws -> Void
  private var purpose: FileBrowsingRequestScope.Purpose = .listings

  public init(
    server: URL, disallowsCellular: Bool, certificate: FileBrowsingClientCertificate?,
    selectWiFiRoute: @escaping @Sendable () async throws -> WiFiRouteReadTransport? = { nil },
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) {
    self.server = server
    self.disallowsCellular = disallowsCellular
    self.certificate = certificate
    self.selectWiFiRoute = selectWiFiRoute
    self.requireCurrent = requireCurrent
  }

  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    try Task.checkCancellation()
    let request = try FileBrowsingRequestScope(server: server).prepare(
      request, disallowsCellular: disallowsCellular, purpose: purpose)
    try await requireCurrent()
    let route = try await selectWiFiRoute()
    try await requireCurrent()
    let response: HTTPResponse
    if let certificate {
      response = try await certificate.send(
        request, maximumResponseBytes: maximumResponseBytes, expectedServer: server, route: route,
        requireCurrent: requireCurrent)
    } else if let route {
      response = try await route.send(request, maximumResponseBytes: maximumResponseBytes)
    } else {
      response = try await URLSessionTransport().send(
        request, maximumResponseBytes: maximumResponseBytes)
    }
    try Task.checkCancellation()
    try await requireCurrent()
    return response
  }

  public func forSearch() -> Self {
    selecting(.search)
  }

  public func forFolderReads(at folder: URL) -> Self {
    selecting(.folder(folder))
  }

  public func forThumbnail(for item: CloudItem, in space: CloudSpace) throws -> Self {
    selecting(.thumbnail(try FileThumbnailClient.previewURL(for: item, in: space, server: server)))
  }

  public func forDrawingThumbnail(for item: CloudItem, in space: CloudSpace) throws -> Self {
    selecting(
      .thumbnail(try FileThumbnailClient.drawingPreviewURL(for: item, in: space, server: server)))
  }

  private func selecting(_ purpose: FileBrowsingRequestScope.Purpose) -> Self {
    var result = self
    result.purpose = purpose
    return result
  }

  public func downloader(for file: URL, in spaceRoot: URL) -> FileDownloader {
    FileDownloader(
      transport: Read(connection: self, file: file, spaceRoot: spaceRoot))
  }

  public func ordinaryCopyReader(
    account: CloudAccount, item: CloudItem, space: CloudSpace
  ) -> OrdinaryFileCopyReader {
    let directory = item.url.deletingLastPathComponent()
    return OrdinaryFileCopyReader(
      account: account, metadataTransport: forFolderReads(at: directory),
      transport: Read(connection: self, file: item.url, spaceRoot: space.davRoot))
  }

  private struct Read: FileDownloadTransport {
    let connection: FileBrowsingConnectionTransport
    let file: URL
    let spaceRoot: URL

    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try Task.checkCancellation()
      let request = try FileBrowsingRequestScope(server: connection.server).prepareDownload(
        request, expectedFile: file, spaceRoot: spaceRoot,
        disallowsCellular: connection.disallowsCellular)
      try await connection.requireCurrent()
      let route = try await connection.selectWiFiRoute()
      try await connection.requireCurrent()
      if let certificate = connection.certificate {
        try await certificate.receive(
          request, expectedServer: connection.server, route: route,
          requireCurrent: connection.requireCurrent,
          validate: validate, consume: consume)
      } else if let route {
        try await route.receive(request, validate: validate, consume: consume)
      } else {
        try await URLSessionFileDownloadTransport().receive(
          request,
          validate: { metadata in
            try await connection.requireCurrent()
            try await validate(metadata)
          },
          consume: { bytes in
            try await connection.requireCurrent()
            try await consume(bytes)
          })
      }
      try await connection.requireCurrent()
    }
  }
}
