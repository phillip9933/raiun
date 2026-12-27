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

  fileprivate func send(
    _ request: URLRequest, maximumResponseBytes: Int, expectedServer: URL,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> HTTPResponse {
    try await withSession(
      request, expectedServer: expectedServer, resourceTimeout: 90, requireCurrent: requireCurrent
    ) { session, delegate in
      let response = try await URLSessionTransport.send(
        request, over: session, maximumResponseBytes: maximumResponseBytes)
      try Self.validateResponse(
        status: response.status, url: response.url, request: request, delegate: delegate)
      return response
    }
  }

  fileprivate func receive(
    _ request: URLRequest, expectedServer: URL,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    try await withSession(
      request, expectedServer: expectedServer, resourceTimeout: 3_600,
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
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    operation: (URLSession, ClientCertificateProbeDelegate) async throws -> Value
  ) async throws -> Value {
    guard let url = request.url,
      scope.endpoint.server.absoluteString.utf8.elementsEqual(expectedServer.absoluteString.utf8)
    else { throw CloudError.invalidEndpoint }
    try scope.endpoint.sameOrigin(url, allowQuery: request.httpMethod == "GET")
    guard scope.systemRouteIsDirect(to: url) else { throw CloudError.network }
    guard let identity = credential.withLock({ $0 }) else { throw CancellationError() }

    let ticket = ClientCertificateProbeTicket()
    defer { ticket.invalidate() }
    let configuration = URLSessionTransport.ephemeralConfiguration()
    configuration.httpMaximumConnectionsPerHost = 1
    configuration.timeoutIntervalForResource = resourceTimeout
    configuration.connectionProxyDictionary = [:]
    configuration.allowsCellularAccess = request.allowsCellularAccess
    let urlBytes = Array(url.absoluteString.utf8)
    let method = request.httpMethod
    let delegate = ClientCertificateProbeDelegate(
      scope: scope, credential: identity,
      requireCurrent: {
        try requireCurrent()
        guard self.credential.withLock({ $0 != nil }) else { throw CancellationError() }
      }, ticket: ticket, routeURL: url,
      requestMatcher: { candidate in
        candidate?.httpMethod == method
          && candidate?.url?.absoluteString.utf8.elementsEqual(urlBytes) == true
      })
    // A single task gets the identity. No redirect, connection reuse or retry through a new origin.
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    try await requireCurrent()
    let response = try await operation(session, delegate)
    try await requireCurrent()
    return response
  }

  private static func validateResponse(
    status: Int, url: URL?, request: URLRequest, delegate: ClientCertificateProbeDelegate
  ) throws {
    guard delegate.systemTrustAccepted, !delegate.challengeWasRefused,
      let requestURL = request.url, let url,
      url.absoluteString.utf8.elementsEqual(requestURL.absoluteString.utf8),
      !(300..<400).contains(status)
    else { throw CloudError.invalidResponse }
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
    let response: HTTPResponse
    if let certificate {
      response = try await certificate.send(
        request, maximumResponseBytes: maximumResponseBytes, expectedServer: server,
        requireCurrent: requireCurrent)
    } else if let route = try await selectWiFiRoute() {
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
      if let certificate = connection.certificate {
        try await certificate.receive(
          request, expectedServer: connection.server, requireCurrent: connection.requireCurrent,
          validate: validate, consume: consume)
      } else if let route = try await connection.selectWiFiRoute() {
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
