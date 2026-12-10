import Foundation
import XCTest

@testable import RaiunCore

final class CurrentProfileClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!
  private let endpoint = URL(
    string: "https://cloud.example.test/install/ocs/v2.php/cloud/user?format=json")!

  func testFixedAuthenticatedBoundedReadAndCanonicalIdentity() async throws {
    let transport = ProfileTransport(response(body: success("opaque-user")))
    let profile = try await CurrentProfileClient(
      server: server.appendingPathComponent(""), transport: transport
    ).read(credential: .bearer("synthetic-token"))
    XCTAssertEqual(profile.server.absoluteString, server.absoluteString)
    XCTAssertEqual(profile.userID, "opaque-user")
    XCTAssertEqual(profile.displayName, "Example person")
    let requests = await transport.requests
    let bounds = await transport.bounds
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(bounds, [65_536])
    XCTAssertEqual(request.url, endpoint)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertNil(request.httpBody)
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    XCTAssertEqual(request.value(forHTTPHeaderField: "OCS-APIRequest"), "true")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
  }

  func testIdentityComparisonPreservesUnicodeCaseAndServerScope() async throws {
    let composed = try await read(success("é"))
    let decomposed = try await read(success("e\u{0301}"))
    XCTAssertFalse(composed.hasSameIdentity(as: decomposed))
    let repeated = try await read(success("é"))
    XCTAssertTrue(composed.hasSameIdentity(as: repeated))
    let upper = try await read(success("USER"))
    let lower = try await read(success("user"))
    XCTAssertFalse(upper.hasSameIdentity(as: lower))
    let other = AuthenticatedCurrentProfile(
      server: URL(string: "https://other.example.test")!, userID: "é", displayName: nil)
    XCTAssertFalse(composed.hasSameIdentity(as: other))
  }

  func testMalformedOrRedundantIdentityNeverProducesAProfile() async throws {
    let bodies = [
      "", "{}", "[]", #"{"ocs":{"meta":{"statuscode":200},"data":[]}}"#,
      #"{"ocs":{"meta":{"statuscode":true},"data":{"id":"user"}}}"#,
      #"{"ocs":{"meta":{"statuscode":"200"},"data":{"id":"user"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200,"status":"error"},"data":{"id":"user"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":42}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"\ud800"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200,"statuscode":100},"data":{"id":"user"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":""}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"  "}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"a\nb"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"a","id":"a"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"a","\u0069d":"b"}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{"id":"a"},"data":{"id":"b"}}}"#,
      success(String(repeating: "a", count: 1_025)),
      String(repeating: "[", count: 17) + "0" + String(repeating: "]", count: 17),
    ]
    for body in bodies {
      do {
        _ = try await read(body)
        XCTFail("Malformed or ambiguous identity was accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    }
  }

  func testDeniedUnsupportedPartialRedirectAndOversizedResponsesFailClosed() async throws {
    for status in [204, 206, 302, 401, 403, 404, 405, 501] {
      await expect(response(status: status, body: success("user")), error: .http(status))
    }
    for status in [401, 403, 404, 405, 501] {
      await expect(
        response(body: #"{"ocs":{"meta":{"statuscode":\#(status)},"data":null}}"#),
        error: .http(status))
    }
    await expect(
      response(body: #"{"ocs":{"meta":{"statuscode":403},"data":[]}}"#), error: .http(403))
    await expect(
      response(body: success("user"), url: server.appendingPathComponent("other")),
      error: .invalidResponse)
    await expect(
      response(body: success("user"), contentRange: "bytes 0-10/100"), error: .invalidResponse)
    await expect(
      response(
        body: success("user"),
        url: URL(string: "https://other.example.test/ocs/v2.php/cloud/user?format=json")),
      error: .invalidResponse)
    await expect(
      HTTPResponse(status: 200, body: Data(success("user").utf8)), error: .invalidResponse)
    await expect(response(body: String(repeating: " ", count: 65_537)), error: .responseTooLarge)
    await expect(
      HTTPResponse(status: 200, body: Data([0xFF]), url: endpoint), error: .invalidResponse)
  }

  func testDisplayMetadataIsOptionalAndNeverBecomesIdentity() async throws {
    for display in [#"null"#, #"42"#, #""line\nbreak""#, #""   ""#] {
      let profile = try await read(
        #"{"ocs":{"meta":{"statuscode":100,"status":"ok"},"data":{"id":"user","display-name":\#(display)}}}"#
      )
      XCTAssertEqual(profile.userID, "user")
      XCTAssertNil(profile.displayName)
    }
  }

  func testInvalidEndpointAndCredentialSendNothing() async throws {
    let transport = ProfileTransport(response(body: success("user")))
    for url in [
      "http://cloud.example.test", "https://cloud.example.test/path?unexpected=1",
      "https://cloud.example.test/a/%2e%2e",
    ] {
      do {
        _ = try await CurrentProfileClient(server: URL(string: url)!, transport: transport).read(
          credential: .bearer("synthetic"))
        XCTFail("Invalid endpoint accepted")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    }
    do {
      _ = try await CurrentProfileClient(server: server, transport: transport).read(
        credential: .bearer("bad\ntoken"))
      XCTFail("Invalid credential accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidCredential) }
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testCancellationAndUnexpectedTransportErrorsExposeNoServerDetails() async throws {
    let failure = ProfileFailureTransport()
    do {
      _ = try await CurrentProfileClient(server: server, transport: failure).read(
        credential: .bearer("synthetic"))
      XCTFail("Unexpected transport error accepted")
    } catch { XCTAssertEqual(error as? CloudError, .network) }
    let transport = ProfileCancellationTransport(response: response(body: success("user")))
    let reader = CurrentProfileClient(server: server, transport: transport)
    let pending = Task { try await reader.read(credential: .bearer("synthetic")) }
    do {
      _ = try await pending.value
      XCTFail("Cancelled response published a profile")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  private func success(_ id: String) -> String {
    let data: [String: Any] = [
      "ocs": [
        "meta": ["statuscode": 200, "status": "ok"],
        "data": ["id": id, "display-name": " Example person "],
      ]
    ]
    return String(decoding: try! JSONSerialization.data(withJSONObject: data), as: UTF8.self)
  }

  private func response(
    status: Int = 200, body: String, contentRange: String? = nil, url: URL? = nil
  ) -> HTTPResponse {
    HTTPResponse(
      status: status, body: Data(body.utf8), contentRange: contentRange, url: url ?? endpoint)
  }

  private func read(_ body: String) async throws -> AuthenticatedCurrentProfile {
    try await CurrentProfileClient(
      server: server, transport: ProfileTransport(response(body: body))
    ).read(credential: .bearer("synthetic"))
  }

  private func expect(_ response: HTTPResponse, error: CloudError) async {
    do {
      _ = try await CurrentProfileClient(server: server, transport: ProfileTransport(response))
        .read(credential: .bearer("synthetic"))
      XCTFail("Unsafe response accepted")
    } catch let actual { XCTAssertEqual(actual as? CloudError, error) }
  }
}

private actor ProfileTransport: HTTPTransport {
  private let response: HTTPResponse
  private(set) var requests: [URLRequest] = []
  private(set) var bounds: [Int] = []
  init(_ response: HTTPResponse) { self.response = response }
  func send(_ request: URLRequest, maximumResponseBytes: Int) -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    return response
  }
}

private struct ProfileFailureTransport: HTTPTransport {
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    throw NSError(domain: "synthetic-private-server-detail", code: 1)
  }
}

private struct ProfileCancellationTransport: HTTPTransport {
  let response: HTTPResponse
  func send(_ request: URLRequest, maximumResponseBytes: Int) -> HTTPResponse {
    withUnsafeCurrentTask { $0?.cancel() }
    return response
  }
}
