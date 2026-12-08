import Foundation
import XCTest

@testable import RaiunCore

private actor InviteDirectoryTransport: HTTPTransport {
  private var bodies: [Data]
  private let replyURL: URL?
  private(set) var requests: [URLRequest] = []
  private(set) var limits: [Int] = []

  init(_ bodies: [Data], replyURL: URL? = nil) {
    self.bodies = bodies
    self.replyURL = replyURL
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    guard !bodies.isEmpty else { throw CloudError.network }
    return HTTPResponse(status: 200, body: bodies.removeFirst(), url: replyURL ?? request.url)
  }
}

final class SpaceMemberInviteDirectoryClientTests: XCTestCase {
  private let server = URL(string: "https://example.test/install")!
  private var account: CloudAccount {
    CloudAccount(id: "owner", server: server, displayName: "Owner")
  }

  private func listing(
    drive: String = "space!root",
    actions: [String]? = ["libre.graph/driveItem/permissions/create"]
  ) -> SpaceMembersListing {
    SpaceMembersListing(
      accountID: account.id,
      space: CloudSpace(
        id: drive, name: "Project",
        davRoot: URL(string: "https://example.test/install/dav/spaces/space")!,
        rootItemID: "root", isProject: true),
      members: [], allowedRoles: nil, allowedActions: actions, server: server)
  }

  func testFindsOnlyExplicitMembersUsingCanonicalGraphRouteAndOneEncodedPhrase() async throws {
    let name = "Me\u{301}mber"
    let body = try JSONSerialization.data(withJSONObject: [
      "value": [
        ["id": "graph-id", "displayName": name, "userType": "Member"],
        ["id": "guest-id", "displayName": "Guest", "userType": "Guest"],
        ["id": "external-id", "displayName": "External", "userType": "Federated"],
        ["id": "untyped-id", "displayName": "Untyped"],
        ["id": "unknown-id", "displayName": "Unknown", "userType": "member"],
      ]
    ])
    let transport = InviteDirectoryTransport([body])
    let client = SpaceMemberInviteDirectoryClient(account: account, transport: transport)
    let results = try await client.search(
      query: "  Pat + & Co  ", kind: .user, in: listing(), credential: .bearer("synthetic"),
      requireCurrent: {})
    XCTAssertEqual(results.map(\.id), ["graph-id"])
    XCTAssertEqual(results.first.map { Data($0.name.utf8) }, Data(name.utf8))
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    let url = try XCTUnwrap(request.url)
    let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.path, "/install/graph/v1.0/users")
    XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "$search", value: "\"Pat + & Co\"")])
    XCTAssertTrue(url.absoluteString.contains("%2B"))
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertNil(request.httpBody)
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
    let limits = await transport.limits
    XCTAssertEqual(limits, [SpaceMemberInviteDirectoryClient.maximumBytes])
  }

  func testRevalidationRepeatsGroupSearchAndRejectsChangedNameOrProject() async throws {
    let original = Data(#"{"value":[{"id":"graph-group","displayName":"Engineering"}]}"#.utf8)
    let renamed = Data(#"{"value":[{"id":"graph-group","displayName":"Different name"}]}"#.utf8)
    let transport = InviteDirectoryTransport([original, original, renamed])
    let client = SpaceMemberInviteDirectoryClient(account: account, transport: transport)
    let credential = AccessCredential.bearer("synthetic")
    let found = try await client.search(
      query: "Eng", kind: .group, in: listing(), credential: credential, requireCurrent: {})
    let selected = try XCTUnwrap(found.first)
    XCTAssertEqual(selected.kind, .group)
    let wrongProject = try await client.revalidate(
      selected, in: listing(drive: "other!root"), credential: credential, requireCurrent: {})
    XCTAssertNil(wrongProject)
    let same = try await client.revalidate(
      selected, in: listing(), credential: credential, requireCurrent: {})
    XCTAssertEqual(same?.key, selected.key)
    let changed = try await client.revalidate(
      selected, in: listing(), credential: credential, requireCurrent: {})
    XCTAssertNil(changed)
    let requests = await transport.requests
    XCTAssertEqual(
      requests.map { $0.url?.path }, Array(repeating: "/install/graph/v1.0/groups", count: 3))
    XCTAssertEqual(Set(requests.compactMap(\.url)).count, 1)
  }

  func testRejectsContinuationDuplicateAndForeignResponseWithoutFollowing() async throws {
    let fixtures: [(String, URL?)] = [
      (#"{"value":[],"@odata.nextLink":"https://other.test/next"}"#, nil),
      (#"{"value":[],"@odata.nextLink":null}"#, nil),
      (#"{"value":[],"@odata.deltaLink":"https://other.test/delta"}"#, nil),
      (#"{"value":[{"id":"one","displayName":"First"},{"id":"one","displayName":"Second"}]}"#, nil),
      (#"{"value":[]}"#, URL(string: "https://other.test/groups")),
    ]
    for (fixture, replyURL) in fixtures {
      let transport = InviteDirectoryTransport([Data(fixture.utf8)], replyURL: replyURL)
      let client = SpaceMemberInviteDirectoryClient(account: account, transport: transport)
      do {
        _ = try await client.search(
          query: "One", kind: .group, in: listing(), credential: .bearer("synthetic"),
          requireCurrent: {})
        XCTFail("The result must fail closed")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testCapabilityQueryAndAdmissionAreCheckedBeforeDispatch() async throws {
    let transport = InviteDirectoryTransport([])
    let client = SpaceMemberInviteDirectoryClient(account: account, transport: transport)
    do {
      _ = try await client.search(
        query: "Any", kind: .user, in: listing(actions: nil), credential: .bearer("synthetic"),
        requireCurrent: {})
      XCTFail("Create action is required")
    } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    do {
      _ = try await client.search(
        query: #"One" OR "Two"#, kind: .user, in: listing(), credential: .bearer("synthetic"),
        requireCurrent: {})
      XCTFail("The query must be one safe phrase")
    } catch { XCTAssertEqual(error as? RecipientSearchError, .invalidQuery) }
    do {
      _ = try await client.search(
        query: "Any", kind: .user, in: listing(), credential: .bearer("synthetic"),
        requireCurrent: { throw CancellationError() })
      XCTFail("Withdrawn admission must stop the request")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
  }
}
