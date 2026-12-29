import CFNetwork
import CoreFoundation
import Foundation
import Security
import Synchronization

public enum ClientCertificateProbeResult: Equatable, Sendable {
  /// The scoped identity was supplied to URLSession for the exact HTTPS challenge.
  /// This does not prove that the remote server accepted or used the certificate.
  case identityOffered(statusCode: Int)

  /// System trust succeeded and the HTTP request completed without a client-certificate challenge.
  case noClientCertificateChallenge(statusCode: Int)
}

/// A foreground attempt can release its identity to one TLS challenge at most.
public final class ClientCertificateProbeTicket: Sendable {
  private enum State { case ready, offered, revoked }
  private let state = Mutex(State.ready)

  public init() {}

  public var isCurrent: Bool { state.withLock { $0 != .revoked } }

  public func invalidate() { state.withLock { $0 = .revoked } }

  func claimIdentityOffer() -> Bool {
    state.withLock { current in
      guard current == .ready else { return false }
      current = .offered
      return true
    }
  }
}

/// Performs one user-requested, account-server-only certificate HEAD probe.
///
/// The PKCS#12 identity is imported to memory only. No trust anchors are added and no other
/// request, redirect, proxy challenge, or URLSession task can receive the identity.
public struct ClientCertificateProbe: Sendable {
  public static let maximumPKCS12Bytes = 256 * 1_024
  private static let maximumPassphraseBytes = 4_096

  private let scope: ClientCertificateProbeScope

  public init(server: URL) throws {
    scope = try ClientCertificateProbeScope(server: server)
  }

  public func check(
    pkcs12: Data,
    passphrase: String,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    ticket: ClientCertificateProbeTicket
  ) async throws -> ClientCertificateProbeResult {
    defer { ticket.invalidate() }
    try Task.checkCancellation()
    try await requireCurrent()
    try requireCurrentTicket(ticket)
    let credential = try Self.importCredential(pkcs12: pkcs12, passphrase: passphrase)
    guard scope.systemRouteIsDirect() else { throw CloudError.network }
    try Task.checkCancellation()
    try await requireCurrent()
    try requireCurrentTicket(ticket)

    // This ephemeral, one-task session has no cookie, credential, or disk-cache store.
    // The only credential is held in memory for this request.
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 15
    configuration.httpMaximumConnectionsPerHost = 1
    configuration.connectionProxyDictionary = [:]

    let delegate = ClientCertificateProbeDelegate(
      scope: scope, credential: credential, requireCurrent: requireCurrent, ticket: ticket)
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(
      url: scope.endpoint.server, cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: 15)
    request.httpMethod = "HEAD"
    request.httpShouldHandleCookies = false
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

    try Task.checkCancellation()
    try await requireCurrent()
    try requireCurrentTicket(ticket)
    let response: URLResponse
    let bytes: URLSession.AsyncBytes
    do {
      (bytes, response) = try await session.bytes(for: request)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      try Task.checkCancellation()
      try await requireCurrent()
      try requireCurrentTicket(ticket)
      throw CloudError.network
    } catch {
      try Task.checkCancellation()
      try await requireCurrent()
      try requireCurrentTicket(ticket)
      throw CloudError.network
    }

    try Task.checkCancellation()
    try await requireCurrent()
    try requireCurrentTicket(ticket)
    guard let http = response as? HTTPURLResponse,
      let responseURL = http.url,
      responseURL.absoluteString.utf8.elementsEqual(scope.endpoint.server.absoluteString.utf8),
      (200...599).contains(http.statusCode), !(300..<400).contains(http.statusCode),
      delegate.systemTrustAccepted, !delegate.challengeWasRefused
    else { throw CloudError.invalidResponse }
    try HTTPResponse.validateContentRange(http.value(forHTTPHeaderField: "Content-Range"))

    // HEAD must not deliver a representation body. Stop at the first byte and invalidate the
    // session rather than accepting or buffering an unexpected response.
    do {
      for try await _ in bytes {
        throw CloudError.invalidResponse
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch let error as URLError where error.code == .cancelled {
      try Task.checkCancellation()
      try await requireCurrent()
      try requireCurrentTicket(ticket)
      throw CloudError.network
    } catch {
      try Task.checkCancellation()
      try await requireCurrent()
      try requireCurrentTicket(ticket)
      throw CloudError.network
    }

    try Task.checkCancellation()
    try await requireCurrent()
    try requireCurrentTicket(ticket)
    if delegate.identityWasOffered {
      return .identityOffered(statusCode: http.statusCode)
    }
    return .noClientCertificateChallenge(statusCode: http.statusCode)
  }

  static func importCredential(pkcs12: Data, passphrase: String) throws -> URLCredential {
    guard !pkcs12.isEmpty, pkcs12.count <= Self.maximumPKCS12Bytes,
      passphrase.utf8.count <= Self.maximumPassphraseBytes
    else { throw CloudError.invalidCredential }
    guard #available(iOS 18.0, macOS 15.0, *) else {
      // Never retry a failed memory-only import with a persistent Keychain import.
      throw CloudError.invalidCredential
    }
    let options: [String: Any] = [
      kSecImportExportPassphrase as String: passphrase,
      kSecImportToMemoryOnly as String: kCFBooleanTrue as Any,
    ]
    var imported: CFArray?
    guard SecPKCS12Import(pkcs12 as CFData, options as CFDictionary, &imported) == errSecSuccess,
      let items = imported as? [[String: Any]]
    else { throw CloudError.invalidCredential }

    var identities: [SecIdentity] = []
    for item in items {
      guard let value = item[kSecImportItemIdentity as String] else { continue }
      let identity = value as CFTypeRef
      guard CFGetTypeID(identity) == SecIdentityGetTypeID() else {
        throw CloudError.invalidCredential
      }
      // The runtime CF type is checked above; Security returns SecIdentity through CF bridging.
      identities.append(identity as! SecIdentity)
      guard identities.count == 1 else { throw CloudError.invalidCredential }
    }
    guard let identity = identities.first else { throw CloudError.invalidCredential }
    return URLCredential(identity: identity, certificates: nil, persistence: .forSession)
  }
}

private func requireCurrentTicket(_ ticket: ClientCertificateProbeTicket) throws {
  guard ticket.isCurrent else { throw CancellationError() }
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

  func admitsTaskRequest(_ request: URLRequest?) -> Bool {
    request?.httpMethod == "HEAD"
      && request?.url?.absoluteString.utf8.elementsEqual(endpoint.server.absoluteString.utf8)
        == true
  }

  private static func isCanonicalDNSName(_ host: String) -> Bool {
    !host.isEmpty && !host.hasPrefix(".") && !host.hasSuffix(".") && !host.contains("..")
      && host.utf8.allSatisfy { byte in
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
          || byte == 45 || byte == 46
      }
  }

  func systemRouteIsDirect(to url: URL? = nil) -> Bool {
    guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
      return false
    }
    let proxies = CFNetworkCopyProxiesForURL((url ?? endpoint.server) as CFURL, settings)
      .takeRetainedValue()
    guard let entries = proxies as? [[String: Any]], entries.count == 1,
      let kind = entries[0][kCFProxyTypeKey as String] as? String
    else { return false }
    return kind == (kCFProxyTypeNone as String)
  }
}

final class ClientCertificateProbeDelegate: NSObject, URLSessionTaskDelegate, @unchecked
  Sendable
{
  private enum Handshake: Equatable, Sendable {
    case awaitingTrust
    case trustAccepted(leaf: Data)
    case identityPending(leaf: Data)
    case identityOffered(leaf: Data)
    case refused
  }

  private enum Decision: Sendable {
    case performDefaultHandling
    case offerIdentity
    case cancel
  }

  private let scope: ClientCertificateProbeScope
  private let credential: URLCredential
  private let requireCurrent: @MainActor @Sendable () throws -> Void
  private let ticket: ClientCertificateProbeTicket
  private let requestMatcher: @Sendable (URLRequest?) -> Bool
  private let routeURL: URL?
  private let wiFiRoute: ClientCertificateWiFiRoute?
  private let handshake = Mutex(Handshake.awaitingTrust)

  var systemTrustAccepted: Bool {
    handshake.withLock { state in
      switch state {
      case .trustAccepted, .identityPending, .identityOffered: true
      case .awaitingTrust, .refused: false
      }
    }
  }

  var identityWasOffered: Bool {
    handshake.withLock { if case .identityOffered = $0 { true } else { false } }
  }

  var challengeWasRefused: Bool {
    handshake.withLock { if case .refused = $0 { true } else { false } }
  }

  init(
    scope: ClientCertificateProbeScope, credential: URLCredential,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void,
    ticket: ClientCertificateProbeTicket,
    routeURL: URL? = nil, wiFiRoute: ClientCertificateWiFiRoute? = nil,
    requestMatcher: (@Sendable (URLRequest?) -> Bool)? = nil
  ) {
    self.scope = scope
    self.credential = credential
    self.requireCurrent = requireCurrent
    self.ticket = ticket
    self.routeURL = routeURL
    self.wiFiRoute = wiFiRoute
    self.requestMatcher = requestMatcher ?? { scope.admitsTaskRequest($0) }
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) ->
      Void
  ) {
    respond(to: challenge, taskIsScoped: true, completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) ->
      Void
  ) {
    let scoped = requestMatcher(task.originalRequest) && requestMatcher(task.currentRequest)
    respond(to: challenge, taskIsScoped: scoped, completionHandler: completionHandler)
  }

  private func respond(
    to challenge: URLAuthenticationChallenge, taskIsScoped: Bool,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) ->
      Void
  ) {
    let space = challenge.protectionSpace
    let current = ticket.isCurrent
    if space.isProxy() && wiFiRoute?.admitsProxyAuthentication(space) == true,
      current, taskIsScoped, challenge.previousFailureCount == 0
    {
      // Only the explicitly configured loopback proxy credentials participate here.
      completionHandler(.performDefaultHandling, nil)
      return
    }
    #if DEBUG && os(iOS) && targetEnvironment(simulator)
      switch space.authenticationMethod {
      case NSURLAuthenticationMethodServerTrust: print("native-tls challenge=server-trust")
      case NSURLAuthenticationMethodClientCertificate: print("native-tls challenge=client-identity")
      default: print("native-tls challenge=other")
      }
    #endif
    let decision: Decision = handshake.withLock { state in
      guard current, taskIsScoped, challenge.previousFailureCount == 0, scope.admits(space) else {
        state = .refused
        return .cancel
      }
      switch (state, space.authenticationMethod) {
      case (.awaitingTrust, NSURLAuthenticationMethodServerTrust),
        (.trustAccepted, NSURLAuthenticationMethodServerTrust),
        (.identityPending, NSURLAuthenticationMethodServerTrust):
        guard let trust = space.serverTrust, SecTrustEvaluateWithError(trust, nil),
          let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
          let leaf = certificates.first
        else {
          state = .refused
          return .cancel
        }
        let accepted = Data(SecCertificateCopyData(leaf) as Data)
        switch state {
        case .awaitingTrust: state = .trustAccepted(leaf: accepted)
        case .trustAccepted(let previous) where previous == accepted: break
        case .identityPending(let previous) where previous == accepted: break
        default:
          state = .refused
          return .cancel
        }
        return .performDefaultHandling
      case (.trustAccepted(let leaf), NSURLAuthenticationMethodClientCertificate):
        guard wiFiRoute != nil || scope.systemRouteIsDirect(to: routeURL) else {
          state = .refused
          return .cancel
        }
        state = .identityPending(leaf: leaf)
        return .offerIdentity
      default:
        state = .refused
        return .cancel
      }
    }

    switch decision {
    case .performDefaultHandling where ticket.isCurrent:
      // System trust does not send a client certificate. Complete it on the delegate queue.
      completeChallenge(.performDefaultHandling, handler: completionHandler)
    case .offerIdentity:
      // Check scene authorization and hand off the identity in one main-actor turn.
      // Never call a Foundation completion handler while holding a mutex.
      Task { @MainActor in
        do {
          try await wiFiRoute?.requireEstablished()
          try requireCurrent()
          guard ticket.claimIdentityOffer() else { throw CancellationError() }
          let offered = handshake.withLock { state -> Bool in
            guard case .identityPending(let leaf) = state else { return false }
            state = .identityOffered(leaf: leaf)
            return true
          }
          guard offered else { throw CancellationError() }
          guard wiFiRoute != nil || scope.systemRouteIsDirect(to: routeURL) else {
            throw CloudError.network
          }
          completeChallenge(.useCredential, handler: completionHandler)
        } catch {
          completeChallenge(.cancelAuthenticationChallenge, handler: completionHandler)
        }
      }
    case .performDefaultHandling, .cancel:
      completeChallenge(.cancelAuthenticationChallenge, handler: completionHandler)
    }
  }

  private func completeChallenge(
    _ disposition: URLSession.AuthChallengeDisposition,
    handler: @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if disposition == .cancelAuthenticationChallenge { handshake.withLock { $0 = .refused } }
    #if DEBUG && os(iOS) && targetEnvironment(simulator)
      switch disposition {
      case .performDefaultHandling: print("native-tls decision=system-trust")
      case .useCredential: print("native-tls decision=offer-once")
      default: print("native-tls decision=refused")
      }
    #endif
    handler(disposition, disposition == .useCredential ? credential : nil)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
