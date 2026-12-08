import Foundation
import XCTest

@testable import RaiunCore

final class ClientCertificateProbeScopeTests: XCTestCase {
  func testScopeMatchesOnlyTheEffectiveHTTPSOrigin() throws {
    let standard = try ClientCertificateProbeScope(
      server: XCTUnwrap(URL(string: "https://cloud.example.test/installation")))
    XCTAssertTrue(standard.admits(origin(host: "CLOUD.example.test", port: 443)))
    XCTAssertTrue(standard.admits(origin(port: 0)))
    XCTAssertFalse(standard.admits(origin(port: 8443)))
    XCTAssertFalse(standard.admits(origin(scheme: "http")))
    XCTAssertFalse(standard.admits(origin(host: "cloud.example.test.")))
    XCTAssertFalse(standard.admits(origin(host: "cloud.example.test.other.test")))
    XCTAssertFalse(standard.admits(origin(host: "login.example.test")))
    XCTAssertFalse(
      standard.admits(
        URLProtectionSpace(
          proxyHost: "cloud.example.test", port: 443, type: NSURLProtectionSpaceHTTPSProxy,
          realm: nil, authenticationMethod: NSURLAuthenticationMethodClientCertificate)))

    let custom = try ClientCertificateProbeScope(
      server: XCTUnwrap(URL(string: "https://cloud.example.test:8443/installation")))
    XCTAssertTrue(custom.admits(origin(port: 8443)))
    XCTAssertFalse(custom.admits(origin(port: 0)))
    XCTAssertFalse(custom.admits(origin(port: 443)))
  }

  func testScopeRefusesUnsafeServerInput() throws {
    for server in [
      "http://cloud.example.test", "https://user@cloud.example.test",
      "https://cloud.example.test./", "https://cloud.example.test:65536",
      "https://cloud.example.test:0", "https://cloud.example.test/?token=synthetic",
    ] {
      XCTAssertThrowsError(try ClientCertificateProbeScope(server: XCTUnwrap(URL(string: server))))
    }
  }

  func testTaskChallengeMustBelongToTheOriginalHEAD() throws {
    let server = try XCTUnwrap(URL(string: "https://cloud.example.test/installation"))
    let scope = try ClientCertificateProbeScope(server: server)
    var request = URLRequest(url: server)
    XCTAssertFalse(scope.admitsTaskRequest(request))
    request.httpMethod = "HEAD"
    XCTAssertTrue(scope.admitsTaskRequest(request))
    request.url = server.appendingPathComponent("different")
    XCTAssertFalse(scope.admitsTaskRequest(request))
    request.url = URL(string: "https://other.example.test/installation")
    XCTAssertFalse(scope.admitsTaskRequest(request))
    XCTAssertFalse(scope.admitsTaskRequest(nil))
  }

  private func origin(
    host: String = "cloud.example.test", port: Int = 443, scheme: String = "https"
  ) -> URLProtectionSpace {
    URLProtectionSpace(
      host: host, port: port, protocol: scheme, realm: nil,
      authenticationMethod: NSURLAuthenticationMethodClientCertificate)
  }
}
