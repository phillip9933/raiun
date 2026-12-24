import Foundation
import XCTest

@testable import RaiunCore

final class WiFiServerRouteTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test:8443/install")!
  private let credential = WiFiRouteProxyCredential(username: "fixture", password: "one-use")
  private let authority = "cloud.example.test:8443"

  func testOnlyExactNameAndCanonicalInstallationAreAdmitted() throws {
    let route = try WiFiServerRoute(
      server: server, localAddress: "192.168.1.22", networkName: "Café")
    XCTAssertTrue(route.matchesNetworkName("Café"))
    XCTAssertFalse(route.matchesNetworkName("Cafe\u{0301}"))
    XCTAssertFalse(route.matchesNetworkName("CAfé"))
    XCTAssertFalse(route.matchesNetworkName(nil))
    XCTAssertNoThrow(try route.requireCanonicalRequest(server))
    XCTAssertNoThrow(try route.requireCanonicalRequest(server.appending(path: "status.php")))
    for url in [
      "http://cloud.example.test:8443/install", "https://other.example.test:8443/install",
      "https://192.168.1.22:8443/install", "https://cloud.example.test/install",
      "https://cloud.example.test:8443/installation", "https://cloud.example.test:8443/install/%2F",
    ] {
      XCTAssertThrowsError(try route.requireCanonicalRequest(URL(string: url)!))
    }
  }

  func testOnlyUnambiguousRFC1918AddressesAndUsableNetworkNamesAreAdmitted() throws {
    for address in ["10.0.0.20", "172.16.9.42", "172.31.255.8", "192.168.1.22"] {
      XCTAssertNoThrow(
        try WiFiServerRoute(server: server, localAddress: address, networkName: "Home"))
    }
    for address in [
      "8.8.8.8", "172.15.1.7", "172.32.1.7", "192.169.1.7", "127.0.0.1", "::1",
      "192.168.001.1", "0xc0a80101", "192.168.259.1", "192.168.1.22:443",
      "user@192.168.1.22", "192.168.1.22/path", "192.168.1.22 ", "cloud.example.test",
    ] {
      XCTAssertThrowsError(
        try WiFiServerRoute(server: server, localAddress: address, networkName: "Home"))
    }
    for network in ["", "  ", "hidden\n", String(repeating: "a", count: 33)] {
      XCTAssertThrowsError(
        try WiFiServerRoute(server: server, localAddress: "192.168.1.22", networkName: network))
    }
    for canonical in ["https://cloud.example.test:0", "https://127.0.0.1", "https://[::1]"] {
      XCTAssertThrowsError(
        try WiFiServerRoute(
          server: URL(string: canonical)!, localAddress: "192.168.1.22", networkName: "Home"))
    }
  }

  func testProxyChallengesOnlyExactConnectAndAcceptsAuthenticatedFragmentedHandshakeOnce() {
    var parser = WiFiRouteConnect()
    XCTAssertEqual(read(connect(), with: &parser), .authenticate)
    XCTAssertEqual(read(connect(token: goodToken), with: &parser), .refused)

    let request = connect(token: goodToken, authority: "CLOUD.example.test:8443")
    parser = WiFiRouteConnect()
    XCTAssertEqual(read(String(request.prefix(20)), with: &parser), .incomplete)
    XCTAssertEqual(read(String(request.dropFirst(20)), with: &parser), .accepted)
    XCTAssertEqual(read(request, with: &parser), .refused)
  }

  func testProxyRefusesUnexpectedAuthorityAuthenticationAndPipelining() {
    for request in [
      connect(token: goodToken, authority: "outside.example.test:8443"),
      connect(token: goodToken, authority: "cloud.example.test:443"),
      connect(token: goodToken, authority: "https://cloud.example.test:8443"),
      connect(token: goodToken, headers: "Host: \(authority)\r\n"),
      connect(token: goodToken, host: "local.example.test:8443"),
      connect(token: goodToken, headers: "Transfer-Encoding: chunked\r\n"),
      connect(token: goodToken, headers: "Authorization: Bearer fixture\r\n"),
      connect(token: goodToken, headers: "Proxy-Authorization: Basic \(goodToken)\r\n"),
      connect(token: goodToken, headers: " Cache-Control: no-store\r\n"),
      connect(token: goodToken, headers: "Example: begins\nends\r\n"),
      connect(token: goodToken) + "pipelined",
      connect(token: "invalid"),
      connect().replacingOccurrences(of: "CONNECT", with: "GET"),
      String(repeating: "a", count: WiFiRouteConnect.maximumHeaderBytes + 1),
    ] {
      var parser = WiFiRouteConnect()
      XCTAssertEqual(read(request, with: &parser), .refused)
    }
  }

  private var goodToken: String {
    Data("\(credential.username):\(credential.password)".utf8).base64EncodedString()
  }

  private func connect(
    token: String? = nil, authority: String? = nil, host: String? = nil, headers: String = ""
  ) -> String {
    let destination = authority ?? self.authority
    let auth = token.map { "Proxy-Authorization: Basic \($0)\r\n" } ?? ""
    return
      "CONNECT \(destination) HTTP/1.1\r\nHost: \(host ?? destination)\r\n\(auth)\(headers)\r\n"
  }

  private func read(_ input: String, with parser: inout WiFiRouteConnect) -> WiFiRouteConnect.Result
  {
    parser.receive(Data(input.utf8), authority: authority, credential: credential)
  }
}
