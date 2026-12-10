import Foundation
import XCTest

@testable import RaiunCore

final class ServerConnectionProbeTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!

  func testExplicitCheckUsesOnlyCanonicalInstallationStatusWithoutCredentials() async throws {
    let transport = ProbeTransport()
    let probe = ServerConnectionProbe(server: server, transport: transport)
    let before = await transport.requests
    XCTAssertTrue(before.isEmpty)
    let result = try await probe.check()
    XCTAssertEqual(result, .reachable)
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(request.url?.absoluteString, "https://cloud.example.test/install/status.php")
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertNil(request.httpBody)
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertEqual(request.timeoutInterval, 15)
    let bounds = await transport.bounds
    XCTAssertEqual(bounds, [ServerConnectionProbe.maximumResponseBytes])
  }

  func testStrictResponseBoundsIdentityAndStatusWithoutExposingBody() async throws {
    for transport in [
      ProbeTransport(status: 206), ProbeTransport(contentRange: "bytes 0-1/2"),
      ProbeTransport(url: URL(string: "https://outside.example.test/install/status.php")!),
      ProbeTransport(url: server.appendingPathComponent("different")),
      ProbeTransport(
        body: Data(repeating: 0, count: ServerConnectionProbe.maximumResponseBytes + 1)),
      ProbeTransport(failure: .network),
    ] {
      let result = try await ServerConnectionProbe(server: server, transport: transport).check()
      XCTAssertEqual(result, .failed)
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testSameOriginNonSuccessStatusReportsOnlyTheReceivedStatus() async throws {
    for status in [302, 401, 500] {
      let transport = ProbeTransport(status: status, body: Data("private body".utf8))
      let result = try await ServerConnectionProbe(server: server, transport: transport).check()
      XCTAssertEqual(result, .responded(statusCode: status))
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testMalformedServerNeverSendsARequest() async throws {
    for raw in [
      "http://cloud.example.test", "https://user@cloud.example.test",
      "https://cloud.example.test/?query=1", "https://cloud.example.test/../outside",
    ] {
      let transport = ProbeTransport()
      let result = try await ServerConnectionProbe(server: URL(string: raw)!, transport: transport)
        .check()
      XCTAssertEqual(result, .failed)
      let requests = await transport.requests
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testAuthorityDenialPreventsSendingAndStaleResponsePublication() async throws {
    let neverSent = ProbeTransport()
    do {
      _ = try await ServerConnectionProbe(server: server, transport: neverSent).check {
        throw CancellationError()
      }
      XCTFail("Withdrawn authority must cancel the check.")
    } catch is CancellationError {}
    let requests = await neverSent.requests
    XCTAssertTrue(requests.isEmpty)

    let admitted = ProbeAuthority()
    let transport = ProbeTransport()
    do {
      _ = try await ServerConnectionProbe(server: server, transport: transport).check {
        try await admitted.check()
      }
      XCTFail("A response cannot outlive its captured authority.")
    } catch is CancellationError {}
    let sent = await transport.requests
    XCTAssertEqual(sent.count, 1)
  }

  func testTransportCancellationRemainsCancellation() async throws {
    let transport = ProbeTransport(failure: .cancelled)
    do {
      _ = try await ServerConnectionProbe(server: server, transport: transport).check()
      XCTFail("Cancellation must not become a failed connection result.")
    } catch is CancellationError {}
  }
}

private actor ProbeAuthority {
  private var checks = 0
  func check() throws {
    checks += 1
    if checks > 2 { throw CancellationError() }
  }
}

private actor ProbeTransport: HTTPTransport {
  enum Failure: Sendable { case network, cancelled }
  private let status: Int
  private let body: Data
  private let contentRange: String?
  private let url: URL?
  private let failure: Failure?
  private(set) var requests: [URLRequest] = []
  private(set) var bounds: [Int] = []

  init(
    status: Int = 200, body: Data = Data(), contentRange: String? = nil, url: URL? = nil,
    failure: Failure? = nil
  ) {
    self.status = status
    self.body = body
    self.contentRange = contentRange
    self.url = url
    self.failure = failure
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    switch failure {
    case .network: throw URLError(.notConnectedToInternet)
    case .cancelled: throw URLError(.cancelled)
    case nil: break
    }
    return HTTPResponse(
      status: status, body: body, contentRange: contentRange, url: url ?? request.url)
  }
}
