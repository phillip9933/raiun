import CFNetwork
import Foundation
import Security
import Synchronization

/// The caller must admit the locally managed identity for this exact server before probing.
/// The only request this primitive can construct is an unauthenticated HEAD on the server URL.
struct ClientCertificateProbe {
  private let scope: ClientCertificateProbeScope
  private let credential: URLCredential

  init(server: URL, admittedIdentity: SecIdentity) throws {
    scope = try ClientCertificateProbeScope(server: server)
    // Foundation treats client certificate credentials as session scoped. This session
    // has one task and no credential store. The server must know the intermediates.
    credential = URLCredential(identity: admittedIdentity, certificates: nil, persistence: .forSession)
  }

  func status() async throws -> Int {
    try Task.checkCancellation()
    guard scope.systemRouteIsDirect() else { throw CloudError.network }

    let configuration = URLSessionTransport.ephemeralConfiguration()
    // nil inherits system proxy settings. Apply a separate override to this session.
    configuration.connectionProxyDictionary = [:]
    let delegate = ClientCertificateProbeDelegate(scope: scope, credential: credential)
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(url: scope.endpoint.server)
    request.httpMethod = "HEAD"
    let response: HTTPResponse
    do {
      response = try await URLSessionTransport.receive(request, using: session, maximumResponseBytes: 1)
    } catch is CancellationError {
      // Canceling a Foundation authentication challenge can also produce URLError.cancelled.
      try Task.checkCancellation()
      throw CloudError.network
    }
    guard delegate.offeredIdentity else { throw CloudError.network }
    guard !(300..<400).contains(response.status), response.body.isEmpty else {
      throw CloudError.invalidResponse
    }
    return response.status
  }
}

struct ClientCertificateProbeScope: Sendable {
  let endpoint: EndpointPolicy
  private let host: String
  private let port: Int

  init(server: URL) throws {
    endpoint = try EndpointPolicy(server: server)
    guard let host = server.host, Self.isCanonicalDNSName(host),
      (1...65_535).contains(server.port ?? 443)
    else { throw CloudError.invalidEndpoint }
    self.host = host.lowercased()
    port = server.port ?? 443
  }

  func admits(_ space: URLProtectionSpace) -> Bool {
    guard !space.isProxy(), space.protocol?.lowercased() == "https",
      Self.isCanonicalDNSName(space.host)
    else { return false }
    let effectivePort = space.port == 0 ? 443 : space.port
    return space.host.lowercased() == host && effectivePort == port
  }

  private static func isCanonicalDNSName(_ host: String) -> Bool {
    // Compare ASCII DNS labels only. Do not fold Unicode or strip a terminal dot.
    !host.isEmpty && !host.hasPrefix(".") && !host.hasSuffix(".") && !host.contains("..")
      && host.utf8.allSatisfy { byte in
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
          || byte == 45 || byte == 46
      }
  }

  func systemRouteIsDirect() -> Bool {
    guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
      return false
    }
    let proxies = CFNetworkCopyProxiesForURL(endpoint.server as CFURL, settings).takeRetainedValue()
    guard let entries = proxies as? [[String: Any]], entries.count == 1,
      let kind = entries[0][kCFProxyTypeKey as String] as? String
    else { return false }
    return kind == (kCFProxyTypeNone as String)
  }
}

private final class ClientCertificateProbeDelegate: NSObject, URLSessionTaskDelegate {
  private enum Handshake {
    case awaitingTrust
    case trustAccepted
    case identityOffered
    case refused
  }

  private let scope: ClientCertificateProbeScope
  private let credential: URLCredential
  private let handshake = Mutex(Handshake.awaitingTrust)

  var offeredIdentity: Bool { handshake.withLock { $0 == .identityOffered } }

  init(scope: ClientCertificateProbeScope, credential: URLCredential) {
    self.scope = scope
    self.credential = credential
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) ->
      Void
  ) {
    let space = challenge.protectionSpace
    let disposition: URLSession.AuthChallengeDisposition = handshake.withLock { state in
      if challenge.previousFailureCount == 0, scope.admits(space) {
        switch (state, space.authenticationMethod) {
        case (.awaitingTrust, NSURLAuthenticationMethodServerTrust):
          if let trust = space.serverTrust, SecTrustEvaluateWithError(trust, nil) {
            // Use the original system trust policy and let Foundation/ATS finish its checks.
            state = .trustAccepted
            return .performDefaultHandling
          }
        case (.trustAccepted, NSURLAuthenticationMethodClientCertificate):
          if scope.systemRouteIsDirect() {
            state = .identityOffered
            return .useCredential
          }
        default:
          break
        }
      }
      state = .refused
      return .cancelAuthenticationChallenge
    }
    completionHandler(disposition, disposition == .useCredential ? credential : nil)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) ->
      Void
  ) {
    handshake.withLock { $0 = .refused }
    completionHandler(.cancelAuthenticationChallenge, nil)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
