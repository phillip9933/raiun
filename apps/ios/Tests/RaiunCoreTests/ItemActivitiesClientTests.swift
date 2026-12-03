import Foundation
import XCTest

@testable import RaiunCore

final class ItemActivitiesClientTests: XCTestCase {
  private let target = FileVersionsFixtures.item(id: "storage!item")

  func testFreshOrdinaryItemPrecedesOneBoundedItemScopedQuery() async throws {
    let transport = SearchFixtureTransport(
      FileVersionsFixtures.metadata(current: target) + [SearchFixtures.json(feed)])
    let list = try await makeClient(transport).list(
      for: target, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
    XCTAssertEqual(list.map(\.id), ["new", "old"])
    XCTAssertEqual(list.last?.message, "A {file} changed <Notes> and <Notes>")
    let requests = await transport.recorded()
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "GET"])
    let read = try XCTUnwrap(requests.last)
    let url = try XCTUnwrap(read.url)
    XCTAssertEqual(url.path, "/install/graph/v1beta1/extensions/org.libregraph/activities")
    XCTAssertEqual(
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
      [URLQueryItem(name: "kql", value: "itemid:storage!item AND limit:200 AND sort:desc")])
    XCTAssertEqual(
      read.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-versions-token")
    XCTAssertEqual(read.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertNil(read.httpBody)
    XCTAssertEqual(bounds.last, 2_097_152)
  }

  func testUnsafeQueryTokensAndStaleIdentityDoNotReachTheActivityEndpoint() async throws {
    for id in [
      "storage!item OR *", "foo:bar", "foo%20bar", "", String(repeating: "a", count: 1_025),
    ] {
      let transport = SearchFixtureTransport([])
      do {
        _ = try await makeClient(transport).list(
          for: FileVersionsFixtures.item(id: id), in: FileVersionsFixtures.space,
          credential: FileVersionsFixtures.credential)
        XCTFail("A value outside the query grammar entered the transport")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }

    let changed = FileVersionsFixtures.item(id: "storage!replacement")
    let transport = SearchFixtureTransport(FileVersionsFixtures.metadata(current: changed))
    do {
      _ = try await makeClient(transport).list(
        for: target, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTFail("A replacement item inherited activity authority")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
  }

  func testUnsupportedForbiddenRedirectAndPartialResponsesDoNotBecomeEmptySuccess() async throws {
    let results: [(HTTPResponse, CloudError?)] = [
      (HTTPResponse(status: 404, body: Data()), nil),
      (HTTPResponse(status: 403, body: Data()), .http(403)),
      (HTTPResponse(status: 302, body: Data()), .http(302)),
      (
        HTTPResponse(status: 200, body: Data(feed.utf8), contentRange: "bytes 0-1/8"),
        .invalidResponse
      ),
    ]
    for (response, cloudError) in results {
      let transport = SearchFixtureTransport(
        FileVersionsFixtures.metadata(current: target) + [response])
      do {
        _ = try await makeClient(transport).list(
          for: target, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("An invalid response became an activity list")
      } catch {
        if let cloudError {
          XCTAssertEqual(error as? CloudError, cloudError)
        } else {
          XCTAssertEqual(error as? ItemActivitiesError, .unavailable)
        }
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 3)
    }
  }

  func testMalformedDuplicateAndOversizedActivitiesAreRefused() throws {
    let validRow = """
      {"id":"activity","template":{"message":"Changed"},"times":{"recordedTime":"2026-10-03T08:00:00Z"}}
      """
    let duplicate = "{\"value\":[\(validRow),\(validRow)]}"
    let invalidTime = validRow.replacingOccurrences(of: "2026-10-03T08:00:00Z", with: "invalid")
    let expansion = String(repeating: "x", count: 5_000)
    let oversized = """
      {"value":[{"id":"a","times":{"recordedTime":"2026-10-03T08:00:00Z"},"template":{
      "message":"{a}{a}","variables":{"a":{"name":"\(expansion)"}}}}]}
      """
    for body in ["{}", "{\"value\":null}", duplicate, "{\"value\":[\(invalidTime)]}", oversized] {
      XCTAssertThrowsError(try ItemActivitiesClient.parse(Data(body.utf8))) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    XCTAssertThrowsError(try ItemActivitiesClient.parse(Data(repeating: 0, count: 2_097_153))) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
    XCTAssertEqual(try ItemActivitiesClient.parse(Data(#"{"value":[]}"#.utf8)), [])
  }

  func testCancellationWhileReadingFeedDiscardsEvenAValidResponse() async throws {
    let item = target
    let transport = SearchFixtureTransport(
      FileVersionsFixtures.metadata(current: item) + [SearchFixtures.json(feed)], cancelAtRequest: 3
    )
    let client = makeClient(transport)
    let operation = Task {
      try await client.list(
        for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
    }
    do {
      _ = try await operation.value
      XCTFail("A cancelled activity read returned rows")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 3)
  }

  func testPublicLinkTokenVariableDoesNotEnterActivityText() throws {
    let response = """
      {"value":[{"id":"download","times":{"recordedTime":"2026-10-03T08:00:00Z"},
      "template":{"message":"{resource} was downloaded via public link {token}","variables":{
      "resource":{"name":"Notes.pdf"},"token":{"name":"synthetic-private-link-token"}}}}]}
      """
    let result = try ItemActivitiesClient.parse(Data(response.utf8))
    XCTAssertEqual(result.first?.message, "Notes.pdf was downloaded via public link •••")
  }

  private func makeClient(_ transport: SearchFixtureTransport) -> ItemActivitiesClient {
    ItemActivitiesClient(account: FileVersionsFixtures.account, transport: transport)
  }

  private let feed = """
    {"value":[
    {"id":"old","times":{"recordedTime":"2026-10-03T14:00:00+09:00"},
    "template":{"message":"{user} changed {file} and {file}","variables":{
    "user":{"displayName":"A {file}"},"file":{"name":"<Notes>"}}}},
    {"id":"new","times":{"recordedTime":"2026-10-03T12:00:00.123Z"},
    "template":{"message":"Created","variables":{}}}]}
    """
}
