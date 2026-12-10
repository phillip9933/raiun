import Foundation
import XCTest

@testable import RaiunCore

final class AccountInformationClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!

  func testReadsOnlyTheExactGraphProfileAndCurrentAccountFields() async throws {
    let transport = ProfileTransport(
      body: """
        {
          "id":"synthetic-object","onPremisesSamAccountName":"synthetic-user",
          "displayName":"Synthetic Person","mail":"synthetic@example.test",
          "memberOf":[{"displayName":"Team"},{"displayName":"Editors"},{"id":"unlabeled"}],
          "drive":{"quota":{"used":"350000000","total":1000000000}},
          "photo":{"url":"https://outside.example.test"}
        }
        """)
    let result = try await AccountInformationClient(server: server, transport: transport)
      .read(credential: .bearer("synthetic"))
    XCTAssertEqual(result.username, "synthetic-user")
    XCTAssertEqual(result.displayName, "Synthetic Person")
    XCTAssertEqual(result.email, "synthetic@example.test")
    XCTAssertEqual(result.groups, ["Team", "Editors"])
    XCTAssertEqual(result.quota, .init(used: 350_000_000, total: 1_000_000_000))
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.url?.path, "/install/graph/v1.0/me")
    XCTAssertEqual(
      request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems },
      [URLQueryItem(name: "$expand", value: "memberOf")])
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertFalse(request.httpShouldHandleCookies)
    let bounds = await transport.bounds
    XCTAssertEqual(bounds, [AccountInformationClient.maximumResponseBytes])
  }

  func testUsesGraphIdentifierFallbackAndNoInventedOptionalValues() async throws {
    let transport = ProfileTransport(
      body: """
        {"id":"synthetic-id","displayName":" ","drive":{"quota":{"used":-1,"total":0}}}
        """)
    let result = try await AccountInformationClient(server: server, transport: transport)
      .read(credential: .bearer("synthetic"))
    XCTAssertEqual(result.username, "synthetic-id")
    XCTAssertNil(result.displayName)
    XCTAssertNil(result.email)
    XCTAssertNil(result.quota)
    XCTAssertTrue(result.groups.isEmpty)
  }

  func testRefusesWrongResponseIdentityRedirectAndPartialRepresentations() async throws {
    let cases: [(ProfileTransport, CloudError)] = [
      (.init(body: #"{"id":"safe"}"#, status: 302), .http(302)),
      (
        .init(
          body: #"{"id":"safe"}"#, url: URL(string: "https://outside.example.test/graph/v1.0/me")!),
        .invalidResponse
      ),
      (.init(body: #"{"id":"safe"}"#, contentRange: "bytes 0-1/3"), .invalidResponse),
      (
        .init(body: #"{"id":"safe","memberOf@odata.nextLink":"https://outside.example.test"}"#),
        .invalidResponse
      ),
      (.init(body: #"{"displayName":"Display only"}"#), .invalidResponse),
      (
        .init(
          body: String(repeating: " ", count: AccountInformationClient.maximumResponseBytes + 1)),
        .responseTooLarge
      ),
    ]
    for (transport, expected) in cases {
      do {
        _ = try await AccountInformationClient(server: server, transport: transport)
          .read(credential: .bearer("synthetic"))
        XCTFail("An invalid response produced account information.")
      } catch {
        XCTAssertEqual(error as? CloudError, expected)
      }
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testRejectsHTTPBeforeUsingTransport() async throws {
    let transport = ProfileTransport(body: #"{"id":"synthetic"}"#)
    do {
      _ = try await AccountInformationClient(
        server: URL(string: "http://cloud.example.test")!, transport: transport
      )
      .read(credential: .bearer("synthetic"))
      XCTFail("An HTTP endpoint reached the transport.")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidEndpoint)
    }
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
  }
}

private actor ProfileTransport: HTTPTransport {
  let body: Data
  let status: Int
  let url: URL?
  let contentRange: String?
  private(set) var requests: [URLRequest] = []
  private(set) var bounds: [Int] = []

  init(body: String, status: Int = 200, url: URL? = nil, contentRange: String? = nil) {
    self.body = Data(body.utf8)
    self.status = status
    self.url = url
    self.contentRange = contentRange
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    return HTTPResponse(
      status: status, body: body, contentRange: contentRange, url: url ?? request.url)
  }
}
