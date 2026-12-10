import Foundation
import XCTest

@testable import RaiunCore

final class AccountInformationPhotoMutationTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!
  private let jpeg = Data([0xff, 0xd8, 0x01, 0xff, 0xd9])

  func testUploadUsesExactAuthenticatedRawJPEGRequest() async throws {
    let transport = MutationTransport()
    try await AccountInformationClient(server: server, transport: transport)
      .uploadPhoto(jpeg: jpeg, credential: .bearer("synthetic"), authority: {})
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://cloud.example.test/install/graph/v1.0/me/photo/$value")
    XCTAssertEqual(request.httpMethod, "PATCH")
    XCTAssertEqual(request.httpBody, jpeg)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    XCTAssertFalse(request.httpShouldHandleCookies)
    let bounds = await transport.bounds
    XCTAssertEqual(bounds, [1_024 * 1_024])
  }

  func testDeleteUsesExactEndpointAndTreatsNotFoundAsAlreadyAbsent() async throws {
    let transport = MutationTransport(status: 404)
    try await AccountInformationClient(server: server, transport: transport)
      .removePhoto(credential: .bearer("synthetic"), authority: {})
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(request.httpMethod, "DELETE")
    XCTAssertNil(request.httpBody)
    XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))
  }

  func testInvalidJPEGAndOversizedInputAreRejectedBeforeDispatch() async throws {
    let transport = MutationTransport()
    for bytes in [
      Data(), Data("GIF89a".utf8), Data([0xff, 0xd8, 1]),
      jpeg + Data(repeating: 0, count: AccountInformationClient.maximumPhotoUploadBytes),
    ] {
      do {
        try await AccountInformationClient(server: server, transport: transport)
          .uploadPhoto(jpeg: bytes, credential: .bearer("synthetic"), authority: {})
        XCTFail("Unnormalized, malformed, or oversized bytes must be refused.")
      } catch let error as CloudError { XCTAssertEqual(error, .invalidResponse) }
    }
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testHTTPFailureIsKnownButTransportFailureIsUncertain() async throws {
    do {
      try await AccountInformationClient(server: server, transport: MutationTransport(status: 403))
        .removePhoto(credential: .bearer("synthetic"), authority: {})
      XCTFail("HTTP rejection must be reported.")
    } catch let error as CloudError { XCTAssertEqual(error, .http(403)) }

    do {
      try await AccountInformationClient(server: server, transport: MutationTransport(fails: true))
        .removePhoto(credential: .bearer("synthetic"), authority: {})
      XCTFail("A post-dispatch transport failure has an uncertain outcome.")
    } catch let error as PhotoMutationError { XCTAssertEqual(error, .uncertainOutcome) }
  }

  func testAcceptedTimeoutAndServerErrorRemainUncertain() async throws {
    for status in [202, 408, 502] {
      let transport = MutationTransport(status: status)
      do {
        try await AccountInformationClient(server: server, transport: transport)
          .uploadPhoto(jpeg: jpeg, credential: .bearer("synthetic"), authority: {})
        XCTFail("This response cannot establish the final server photo.")
      } catch let error as PhotoMutationError { XCTAssertEqual(error, .uncertainOutcome) }
      let sent = await transport.requests
      XCTAssertEqual(sent.count, 1)
    }
  }

  func testAuthorityIsCheckedBeforeDispatchAndAfterResponse() async throws {
    let before = MutationTransport()
    do {
      try await AccountInformationClient(server: server, transport: before)
        .removePhoto(credential: .bearer("synthetic")) { throw CancellationError() }
      XCTFail("Withdrawn authority must prevent dispatch.")
    } catch is CancellationError {}
    let noRequests = await before.requests
    XCTAssertTrue(noRequests.isEmpty)

    let after = MutationTransport()
    let authority = MutationAuthority(cancelAfter: 3)
    do {
      try await AccountInformationClient(server: server, transport: after)
        .removePhoto(credential: .bearer("synthetic")) { try await authority.check() }
      XCTFail("A completed mutation must not be published after authority withdrawal.")
    } catch is CancellationError {}
    let sent = await after.requests
    XCTAssertEqual(sent.count, 1)
  }
}

private actor MutationTransport: HTTPTransport {
  private let status: Int
  private let fails: Bool
  private(set) var requests: [URLRequest] = []
  private(set) var bounds: [Int] = []

  init(status: Int = 204, fails: Bool = false) {
    self.status = status
    self.fails = fails
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if fails { throw URLError(.timedOut) }
    return HTTPResponse(status: status, body: Data(), url: request.url)
  }
}

private actor MutationAuthority {
  private let cancelAfter: Int
  private var checks = 0
  init(cancelAfter: Int) { self.cancelAfter = cancelAfter }
  func check() throws {
    checks += 1
    if checks >= cancelAfter { throw CancellationError() }
  }
}
