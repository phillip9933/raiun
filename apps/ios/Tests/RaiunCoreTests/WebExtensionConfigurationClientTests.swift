import Foundation
import XCTest

@testable import RaiunCore

final class WebExtensionConfigurationClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test:8443/install%20name/")!

  func testReadsOnlyPublicConfigurationWithinAccountBase() async throws {
    let body = Data(#"{"apps":["files"]}"#.utf8)
    let transport = ConfigurationTransport { request in
      HTTPResponse(status: 200, body: body, url: request.url)
    }
    let client = try WebExtensionConfigurationClient(server: server, transport: transport)
    let result = try await client.read(disallowsCellular: true) {}
    XCTAssertEqual(result, body)

    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://cloud.example.test:8443/install%20name/config.json")
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    XCTAssertNil(request.httpBody)
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(request.value(forHTTPHeaderField: "Proxy-Authorization"))
    XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertFalse(request.allowsCellularAccess)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertEqual(request.timeoutInterval, 15)
    let limits = await transport.limits
    XCTAssertEqual(limits, [256 * 1_024])
  }

  func testRejectsInvalidAccountServerAddresses() {
    for raw in [
      "http://cloud.example.test", "https://user:password@cloud.example.test",
      "https://cloud.example.test/install?redirect=1", "https://cloud.example.test/install#private",
      "https://cloud.example.test/install/%252e%252e", "https://cloud.example.test/install%2Fchild",
    ] {
      XCTAssertThrowsError(try WebExtensionConfigurationClient(server: URL(string: raw)!)) {
        XCTAssertEqual($0 as? CloudError, .invalidEndpoint, raw)
      }
    }
  }

  func testRejectsRedirectStatusesAndUnexpectedResponseAddresses() async throws {
    let target = server.appendingPathComponent("config.json", isDirectory: false)
    let body = Data("{}".utf8)
    for response in [
      HTTPResponse(status: 302, body: body, url: target),
      HTTPResponse(status: 401, body: body, url: target),
      HTTPResponse(status: 206, body: body, url: target),
      HTTPResponse(status: 200, body: body, contentRange: "bytes 0-1/2", url: target),
      HTTPResponse(status: 200, body: body),
      HTTPResponse(status: 200, body: body, url: server),
      HTTPResponse(
        status: 200, body: body, url: URL(string: "https://other.example.test/config.json")),
    ] {
      let transport = ConfigurationTransport { _ in response }
      let client = try WebExtensionConfigurationClient(server: server, transport: transport)
      do {
        _ = try await client.read(disallowsCellular: false) {}
        XCTFail("Unexpected response escaped the configuration boundary.")
      } catch {
        XCTAssertEqual(error as? CloudError, .invalidResponse)
      }
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testRefusesAnOversizedBodyEvenIfTransportReturnsIt() async throws {
    let transport = ConfigurationTransport { request in
      HTTPResponse(status: 200, body: Data(count: 256 * 1_024 + 1), url: request.url)
    }
    let client = try WebExtensionConfigurationClient(server: server, transport: transport)
    do {
      _ = try await client.read(disallowsCellular: false) {}
      XCTFail("An oversized response escaped the configuration boundary.")
    } catch {
      XCTAssertEqual(error as? CloudError, .responseTooLarge)
    }
  }

  func testWithheldAndWithdrawnAdmissionPreventSendingAndReturningData() async throws {
    let authority = ConfigurationAuthority()
    let transport = ConfigurationTransport { request in
      await authority.withdraw()
      return HTTPResponse(status: 200, body: Data("{}".utf8), url: request.url)
    }
    let client = try WebExtensionConfigurationClient(server: server, transport: transport)
    do {
      _ = try await client.read(disallowsCellular: false) { try await authority.requireCurrent() }
      XCTFail("Response returned after admission was withdrawn.")
    } catch is CancellationError {}
    do {
      _ = try await client.read(disallowsCellular: false) { try await authority.requireCurrent() }
      XCTFail("Read succeeded without admission.")
    } catch is CancellationError {}
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
  }

  func testReadsCompanionHealthUnderAccountBaseWithIndependentBound() async throws {
    let body = Data(
      #"{"service":"document-workflow","apiVersion":1,"ready":true,"instance":"demo"}"#.utf8)
    let transport = ConfigurationTransport { request in
      HTTPResponse(status: 200, body: body, url: request.url)
    }
    let client = try WebExtensionConfigurationClient(server: server, transport: transport)
    let ready = try await client.workflowIsReady(disallowsCellular: true) {}
    XCTAssertTrue(ready)
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://cloud.example.test:8443/install%20name/_workflow/api/healthz")
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    XCTAssertFalse(request.httpShouldHandleCookies)
    let limits = await transport.limits
    XCTAssertEqual(limits, [8 * 1_024])
  }

  func testHealthRequiresTheExpectedServiceVersionReadyFlagAndInstance() async throws {
    for raw in [
      #"{"service":"other","apiVersion":1,"ready":true,"instance":"demo"}"#,
      #"{"service":"document-workflow","apiVersion":2,"ready":true,"instance":"demo"}"#,
      #"{"service":"document-workflow","apiVersion":"1","ready":true,"instance":"demo"}"#,
      #"{"service":"document-workflow","apiVersion":1,"ready":false,"instance":"demo"}"#,
      #"{"service":"document-workflow","apiVersion":1,"ready":1,"instance":"demo"}"#,
      #"{"service":"document-workflow","apiVersion":1,"ready":true,"instance":" "}"#,
      #"{"service":"document-workflow","apiVersion":1,"ready":true}"#,
      "<html>Unexpected proxy page</html>",
    ] {
      let body = Data(raw.utf8)
      let transport = ConfigurationTransport { request in
        HTTPResponse(status: 200, body: body, url: request.url)
      }
      let client = try WebExtensionConfigurationClient(server: server, transport: transport)
      let ready = try await client.workflowIsReady(disallowsCellular: false) {}
      XCTAssertFalse(ready, raw)
    }
  }
}

private actor ConfigurationTransport: HTTPTransport {
  let response: @Sendable (URLRequest) async -> HTTPResponse
  private(set) var requests: [URLRequest] = []
  private(set) var limits: [Int] = []

  init(response: @escaping @Sendable (URLRequest) async -> HTTPResponse) {
    self.response = response
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    return await response(request)
  }
}

private actor ConfigurationAuthority {
  private var current = true

  func withdraw() { current = false }

  func requireCurrent() throws {
    guard current else { throw CancellationError() }
  }
}
