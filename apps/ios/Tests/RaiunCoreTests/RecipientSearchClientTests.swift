import Foundation
import XCTest

@testable import RaiunCore

private actor RecipientSearchTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAt: Int?
  private let failAt: Int?

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil, failAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
    self.failAt = failAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    if requests.count == failAt {
      throw NSError(
        domain: "Synthetic", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "private-query-and-credential"])
    }
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
  func limits() -> [Int] { bounds }
}

@MainActor
final class RecipientSearchClientTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self

  func testTargetBoundSearchUsesGeneralCapabilityAndExactOpaqueQuery() async throws {
    let item = fixture.item(id: "storage$id!/A+B%2F")
    let transport = RecipientSearchTransport(inspection(item) + [response()])
    let query = " A+B & ?#=%2F café "
    let page = try await client(transport).search(
      query: query, for: item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(page.status, .firstPageRefineSearch)
    XCTAssertEqual(page.context.query, query.trimmingCharacters(in: .whitespacesAndNewlines))
    XCTAssertEqual(page.context.accountID, fixture.account.id)
    XCTAssertEqual(page.context.server.absoluteString, fixture.server.absoluteString)
    XCTAssertEqual(page.context.resourceID, item.id)
    XCTAssertEqual(page.context.itemURL, item.url)
    XCTAssertEqual(page.context.space, fixture.space)
    XCTAssertEqual(page.recipients.first?.context.id, page.context.id)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET", "GET"])
    let request = try XCTUnwrap(requests.last)
    let url = try XCTUnwrap(request.url)
    try EndpointPolicy.validate(url, allowQuery: true)
    let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.path, "/ocs/v2.php/apps/files_sharing/api/v1/sharees")
    XCTAssertEqual(
      parts.queryItems,
      [
        .init(name: "format", value: "json"), .init(name: "itemType", value: "file"),
        .init(name: "search", value: page.context.query), .init(name: "page", value: "1"),
        .init(name: "perPage", value: "50"),
      ])
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%252F") == true)
    XCTAssertFalse(parts.percentEncodedQuery?.contains("+") == true)
    XCTAssertNil(request.httpBody)
    XCTAssertFalse(request.httpShouldHandleCookies)
    for (header, value) in [
      "Authorization": "Bearer synthetic-token", "OCS-APIRequest": "true",
      "Accept": "application/json", "Cache-Control": "no-store",
      "X-Requested-With": "XMLHttpRequest",
    ] {
      XCTAssertEqual(request.value(forHTTPHeaderField: header), value)
    }
    XCTAssertNotNil(UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? ""))
    let bounds = await transport.limits()
    XCTAssertEqual(bounds.last, 1_024 * 1_024)
  }

  func testFolderSearchKeepsFileQueryContractAndDistinctSearchContexts() async throws {
    let item = fixture.item(folder: true)
    let transport = RecipientSearchTransport(
      inspection(item) + [response()] + inspection(item) + [response()])
    let first = try await client(transport).search(
      query: "😀", for: item, in: fixture.space, credential: fixture.credential)
    let second = try await client(transport).search(
      query: "person", for: item, in: fixture.space, credential: fixture.credential)
    XCTAssertTrue(first.context.isFolder)
    XCTAssertEqual(first.context.query.utf16.count, 2)
    XCTAssertEqual(first.context.query, "😀")
    XCTAssertNotEqual(first.context.id, second.context.id)
    XCTAssertEqual(first.recipients.first?.context.query, "😀")
    XCTAssertEqual(second.recipients.first?.context.query, "person")
    let requests = await transport.recorded()
    XCTAssertTrue(requests[4].url?.query?.contains("itemType=file") == true)
  }

  func testServerBasePathIsRetainedWithoutRelaxingEndpointPolicy() async throws {
    let server = URL(string: "https://cloud.example.test/prefix")!
    let account = CloudAccount(id: "Owner", server: server, displayName: "Synthetic")
    let space = CloudSpace(
      id: "drive", name: "Personal",
      davRoot: server.appendingPathComponent("dav/spaces/storage"), rootItemID: "root")
    let item = fixture.item(url: space.davRoot.appendingPathComponent("Plan.txt"))
    let discovery = HTTPResponse(
      status: 200,
      body: try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": space.id, "name": space.name,
            "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
          ]
        ]
      ]))
    let transport = RecipientSearchTransport([
      fixture.capability(), discovery,
      fixture.listing([
        fixture.row(space.davRoot, id: "root", folder: true),
        fixture.row(item.url, id: item.id),
      ]), fixture.ocs([]), response(),
    ])
    let page = try await RecipientSearchClient(account: account, transport: transport).search(
      query: "person", for: item, in: space, credential: fixture.credential)
    XCTAssertEqual(page.context.accountID, "Owner")
    XCTAssertEqual(page.context.server.absoluteString, server.absoluteString)
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.last?.url?.path,
      "/prefix/ocs/v2.php/apps/files_sharing/api/v1/sharees")
    try EndpointPolicy(server: server).sameOrigin(
      try XCTUnwrap(requests.last?.url), allowQuery: true)
  }

  func testInvalidQueriesAndUnadmittedTargetsStopBeforeTransport() async {
    let transport = RecipientSearchTransport([])
    for query in [
      "", " ", "a", "é", "ab\n", "ab\u{2028}cd", "ab\u{2029}cd",
      String(repeating: "x", count: 4_097),
    ] {
      do {
        _ = try await client(transport).search(
          query: query, for: fixture.item(),
          in: fixture.space, credential: fixture.credential)
        XCTFail("Invalid query searched recipients")
      } catch { XCTAssertEqual(error as? RecipientSearchError, .invalidQuery) }
    }
    for item in [
      fixture.item(encrypted: true), fixture.item(url: fixture.space.davRoot),
      fixture.item(url: URL(string: "https://foreign.example.test/Plan.txt")!),
    ] {
      do {
        _ = try await client(transport).search(
          query: "person", for: item,
          in: fixture.space, credential: fixture.credential)
        XCTFail("Unadmitted item searched recipients")
      } catch { XCTAssertTrue(error is CloudError) }
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testUnsupportedCapabilityAndReplacedIdentityNeverSearchRecipients() async {
    let unsupported = RecipientSearchTransport([fixture.capability(["api_enabled": false])])
    do {
      _ = try await client(unsupported).search(
        query: "person", for: fixture.item(),
        in: fixture.space, credential: fixture.credential)
      XCTFail("Unsupported server searched recipients")
    } catch { XCTAssertEqual(error as? ItemSharingError, .unsupported) }
    let requests = await unsupported.recorded()
    XCTAssertEqual(requests.count, 1)
    let replaced = RecipientSearchTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "replacement")]),
    ])
    do {
      _ = try await client(replaced).search(
        query: "person", for: fixture.item(),
        in: fixture.space, credential: fixture.credential)
      XCTFail("Replaced target searched recipients")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
    let replacedRequests = await replaced.recorded()
    XCTAssertEqual(replacedRequests.count, 3)
  }

  func testCancellationBeforeInspectionAndAfterEitherResultPreventsPublication() async {
    for cancelAt in [0, 4, 5] {
      let transport = RecipientSearchTransport(
        inspection(fixture.item()) + [response()],
        cancelAt: cancelAt)
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await self.client(transport).search(
          query: "person", for: self.fixture.item(),
          in: self.fixture.space, credential: self.fixture.credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled search published recipients")
      } catch { XCTAssertTrue(error is CancellationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testSearchTransportFailureAndOCSFailureAreRedactedWithoutRetry() async {
    let failure = RecipientSearchTransport(inspection(fixture.item()), failAt: 5)
    do {
      _ = try await client(failure).search(
        query: "person", for: fixture.item(),
        in: fixture.space, credential: fixture.credential)
      XCTFail("Failed transport published recipients")
    } catch {
      XCTAssertEqual(error as? CloudError, .network)
      XCTAssertFalse(error.localizedDescription.contains("private-query-and-credential"))
    }
    let denied = RecipientSearchTransport(
      inspection(fixture.item()) + [
        fixture.ocs(["users": []], status: 403, message: "private-denial")
      ])
    do {
      _ = try await client(denied).search(
        query: "person", for: fixture.item(),
        in: fixture.space, credential: fixture.credential)
      XCTFail("OCS denial published recipients")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .ocs(403))
      XCTAssertFalse(error.localizedDescription.contains("private-denial"))
    }
    let failedRequests = await failure.recorded()
    let deniedRequests = await denied.recorded()
    XCTAssertEqual(failedRequests.count, 5)
    XCTAssertEqual(deniedRequests.count, 5)
  }

  private func client(_ transport: any HTTPTransport) -> RecipientSearchClient {
    RecipientSearchClient(account: fixture.account, transport: transport)
  }

  private func inspection(_ item: CloudItem) -> [HTTPResponse] {
    [
      fixture.capability(), fixture.discovery(),
      fixture.listing([
        fixture.rootRow(), fixture.row(item.url, id: item.id, folder: item.isFolder),
      ]),
      fixture.ocs([]),
    ]
  }

  private func response() -> HTTPResponse {
    fixture.ocs([
      "users": [RecipientSearchFixtures.row("person")], "groups": [],
      "next": "https://untrusted.example.test/never-follow",
    ])
  }
}
