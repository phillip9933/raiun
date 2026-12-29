import Foundation

/// Authority from one canonical CONNECT tunnel. It never supplies the TLS identity to proxy auth.
struct ClientCertificateWiFiRoute: Sendable {
  let port: Int
  let requireEstablished: @Sendable () async throws -> Void

  func admitsProxyAuthentication(_ space: URLProtectionSpace) -> Bool {
    space.isProxy() && space.host == "127.0.0.1" && space.port == port
      && space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic
  }
}
