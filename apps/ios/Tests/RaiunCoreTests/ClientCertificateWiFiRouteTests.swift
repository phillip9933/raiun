import Foundation
import XCTest

@testable import RaiunCore

final class ClientCertificateWiFiRouteTests: XCTestCase {
  func testProxyAuthenticationIsForOnlyTheSelectedLoopbackListener() {
    let route = ClientCertificateWiFiRoute(port: 23_456) {}
    XCTAssertTrue(route.admitsProxyAuthentication(proxy()))
    XCTAssertFalse(route.admitsProxyAuthentication(proxy(host: "192.168.0.10")))
    XCTAssertFalse(route.admitsProxyAuthentication(proxy(port: 23_457)))
    XCTAssertFalse(
      route.admitsProxyAuthentication(proxy(method: NSURLAuthenticationMethodClientCertificate)))
    let origin = URLProtectionSpace(
      host: "127.0.0.1", port: 23_456, protocol: "https", realm: nil,
      authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
    XCTAssertFalse(route.admitsProxyAuthentication(origin))
  }

  private func proxy(
    host: String = "127.0.0.1", port: Int = 23_456,
    method: String = NSURLAuthenticationMethodHTTPBasic
  ) -> URLProtectionSpace {
    URLProtectionSpace(
      proxyHost: host, port: port, type: NSURLProtectionSpaceHTTPProxy, realm: "Raiun Wi-Fi",
      authenticationMethod: method)
  }
}
