import Foundation
import XCTest

@testable import RaiunCore

final class SearchClientTests: XCTestCase {
  func testAuthenticatedDiscoveryPrecedesEscapedCappedReportAndReturnsLocators() async throws {
    let transport = SearchFixtureTransport([
      SearchFixtures.capability(), SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row()]),
    ])
    let scoped = try CheckingBrowsingFixture(
      server: SearchFixtures.server, purpose: .search, base: transport)
    let page = try await SearchClient(account: SearchFixtures.account, transport: scoped).search(
      pattern: "  plan & <notes> \"draft\" 'one'  ", credential: SearchFixtures.credential)
    XCTAssertEqual(page.accountID, SearchFixtures.account.id)
    XCTAssertEqual(page.pattern, "plan & <notes> \"draft\" 'one'")
    XCTAssertEqual(page.locators.first?.resourceID, "plan-id")
    XCTAssertEqual(page.locators.first?.space, SearchFixtures.space)
    XCTAssertFalse(page.isCapped)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "REPORT"])
    XCTAssertEqual(
      requests[0].url?.absoluteString,
      "https://cloud.example.test/ocs/v1.php/cloud/capabilities?format=json")
    XCTAssertEqual(requests[0].value(forHTTPHeaderField: "OCS-APIRequest"), "true")
    XCTAssertEqual(requests[2].url, SearchFixtures.endpoint)
    for request in requests {
      XCTAssertEqual(
        request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-search-token")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
      XCTAssertFalse(request.allowsCellularAccess)
    }
    let report = try XCTUnwrap(
      String(data: try XCTUnwrap(requests.last?.httpBody), encoding: .utf8))
    XCTAssertTrue(
      report.contains(
        "<oc:pattern>plan &amp; &lt;notes&gt; &quot;draft&quot; &apos;one&apos;</oc:pattern>"))
    XCTAssertTrue(report.contains("<oc:limit>51</oc:limit>"))
    XCTAssertTrue(report.contains("<v:integrity-id/>"))
    XCTAssertTrue(report.contains("<d:getcontentlength/>"))
    XCTAssertTrue(report.contains("<d:getlastmodified/>"))
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(bounds, [1_048_576, 16_777_216, 2_097_152])
  }

  func testUnsupportedOrMalformedCapabilitiesNeverReachSpaceDiscoveryOrReport() async throws {
    for response in [
      SearchFixtures.capability("[]"), SearchFixtures.capability("[\"other-report\"]"),
      SearchFixtures.capability("true"), SearchFixtures.capability("[true]"),
      SearchFixtures.capability(
        "[" + Array(repeating: "\"search-files\"", count: 129).joined(separator: ",") + "]"),
      SearchFixtures.capability("[\"" + String(repeating: "x", count: 129) + "\"]"),
      SearchFixtures.capability(meta: "{\"statuscode\":403}"),
      SearchFixtures.json("{\"ocs\":{\"data\":{\"capabilities\":{}}}}"),
      SearchFixtures.json("{\"capabilities\":{\"dav\":{\"reports\":[\"search-files\"]}}}"),
    ] {
      let transport = SearchFixtureTransport([response])
      do {
        _ = try await SearchClient(account: SearchFixtures.account, transport: transport).search(
          pattern: "plan", credential: SearchFixtures.credential)
        XCTFail("Unsupported or malformed capability enabled search")
      } catch let error as SearchError { XCTAssertEqual(error, .unsupported) } catch let error
        as CloudError
      { XCTAssertEqual(error, .invalidResponse) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testInvalidPatternsFailBeforeAnyRequestAndBoundIsUTF8Bytes() async throws {
    for pattern in [
      "  \n\t ", "a\nb", "a\u{0}b", "a\u{FFFF}b", String(repeating: "é", count: 2_049),
    ] {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await SearchClient(account: SearchFixtures.account, transport: transport).search(
          pattern: pattern, credential: SearchFixtures.credential)
        XCTFail("Invalid pattern accepted")
      } catch let error as SearchError { XCTAssertEqual(error, .invalidPattern) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
    let transport = SearchFixtureTransport([
      SearchFixtures.capability(), SearchFixtures.spaces(), SearchFixtures.report([]),
    ])
    let page = try await SearchClient(account: SearchFixtures.account, transport: transport).search(
      pattern: String(repeating: "é", count: 2_048), credential: SearchFixtures.credential)
    XCTAssertEqual(page.pattern.utf8.count, 4_096)
  }

  func testCancellationStopsBetweenEveryNetworkPhaseWithoutReturningPartialResults() async throws {
    for cancelAt in [0, 1, 2, 3] {
      let transport = SearchFixtureTransport(
        [
          SearchFixtures.capability(), SearchFixtures.spaces(),
          SearchFixtures.report([SearchFixtures.row()]),
        ],
        cancelAtRequest: cancelAt)
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await SearchClient(account: SearchFixtures.account, transport: transport).search(
          pattern: "plan", credential: SearchFixtures.credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled search returned results")
      } catch is CancellationError {}
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testRedirectsHttpErrorsAndOversizedBodiesDoNotRetryOrContinue() async throws {
    for phase in 0...2 {
      for code in [302, 401, 403, 500] {
        var responses = [SearchFixtures.capability(), SearchFixtures.spaces()]
        responses = Array(responses.prefix(phase))
        responses.append(HTTPResponse(status: code, body: Data("private-error-body".utf8)))
        let transport = SearchFixtureTransport(responses)
        do {
          _ = try await SearchClient(account: SearchFixtures.account, transport: transport).search(
            pattern: "plan", credential: SearchFixtures.credential)
          XCTFail("HTTP failure accepted")
        } catch let error as CloudError { XCTAssertEqual(error, .http(code)) }
        let requests = await transport.recorded()
        XCTAssertEqual(requests.count, phase + 1)
      }
    }
    for phase in [0, 2] {
      var responses = Array([SearchFixtures.capability(), SearchFixtures.spaces()].prefix(phase))
      responses.append(
        HTTPResponse(
          status: phase == 0 ? 200 : 207,
          body: Data(repeating: 0x20, count: (phase == 0 ? 1_048_576 : 2_097_152) + 1)))
      let transport = SearchFixtureTransport(responses)
      do {
        _ = try await SearchClient(account: SearchFixtures.account, transport: transport).search(
          pattern: "plan", credential: SearchFixtures.credential)
        XCTFail("Unbounded transport body accepted")
      } catch let error as CloudError { XCTAssertEqual(error, .responseTooLarge) }
    }
  }

  func testUntrustedAccountOrDiscoveredSpaceCannotReceiveReport() async throws {
    let foreign = CloudSpace(
      id: "foreign", name: "Foreign",
      davRoot: URL(string: "https://other.example.test/dav/spaces/storage-id")!,
      rootItemID: "foreign-root")
    let duplicate = CloudSpace(
      id: "second-id", name: "Ambiguous", davRoot: SearchFixtures.space.davRoot,
      rootItemID: "another-root")
    for spaces in [[foreign], [SearchFixtures.space, duplicate]] {
      let transport = SearchFixtureTransport([
        SearchFixtures.capability(), SearchFixtures.spaces(spaces), SearchFixtures.report([]),
      ])
      do {
        _ = try await SearchClient(account: SearchFixtures.account, transport: transport).search(
          pattern: "plan", credential: SearchFixtures.credential)
        XCTFail("Untrusted or ambiguous Space accepted")
      } catch is CloudError {}
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
    let account = CloudAccount(
      id: "bad", server: URL(string: "https://cloud.example.test/%252f")!, displayName: "Bad")
    let transport = SearchFixtureTransport([])
    do {
      _ = try await SearchClient(account: account, transport: transport).capability(
        credential: SearchFixtures.credential)
      XCTFail("Unsafe account admitted")
    } catch let error as CloudError { XCTAssertEqual(error, .invalidEndpoint) }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }
}
