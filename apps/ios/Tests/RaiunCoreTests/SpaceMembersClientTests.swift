import Foundation
import XCTest

@testable import RaiunCore

private actor SpaceMembersRecordingTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var limits: [Int] = []
  private let cancelAt: Int?

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }

  func recorded() -> ([URLRequest], [Int]) { (requests, limits) }
}

final class SpaceMembersClientTests: XCTestCase {
  func testFreshProjectSelectionThenOnlyRootPermissionsGETPreservesPrefixAndHeaders() async throws {
    let fixture = SpaceMembersFixtures.self
    let transport = SpaceMembersRecordingTransport([
      try fixture.response(["value": [fixture.drive()]]),
      try fixture.permissions([fixture.member()]),
    ])
    let result = try await Self.client(transport).list(
      in: fixture.space, credential: .bearer("synthetic-token"))
    XCTAssertEqual(result.accountID, fixture.account.id)
    XCTAssertEqual(result.space.name, "Fresh project")
    XCTAssertEqual(result.members.count, 1)
    let (requests, limits) = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    XCTAssertEqual(
      requests.map { $0.url!.absoluteString },
      [
        "https://members.example.test/install/graph/v1.0/me/drives",
        "https://members.example.test/install/graph/v1beta1/drives/space%21root/root/permissions",
      ])
    XCTAssertEqual(limits, [SpaceMembersParser.maximumBytes, SpaceMembersParser.maximumBytes])
    for request in requests {
      XCTAssertNil(request.httpBody)
      XCTAssertFalse(request.httpShouldHandleCookies)
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }
    XCTAssertNoThrow(
      try SpaceMembersEndpoint.admit(try XCTUnwrap(requests.last), server: fixture.server))
  }

  func testPersonalVirtualMissingUnknownAndNonProjectTypesNeverFetchPermissions() async throws {
    let types: [Any] = ["personal", "virtual", "mountpoint", "PROJECT", NSNull(), true]
    for type in types {
      let transport = SpaceMembersRecordingTransport([
        try SpaceMembersFixtures.response(["value": [SpaceMembersFixtures.drive(type: type)]])
      ])
      do {
        _ = try await Self.client(transport).list(
          in: SpaceMembersFixtures.space, credential: .bearer("synthetic-token"))
        XCTFail("Only a freshly selected project Space may reach permissions")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testChangedRootIdentityPathEncryptedDeletedAndMissingSelectionStopAtDiscovery() async throws
  {
    let fixture = SpaceMembersFixtures.self
    var wrongID = fixture.drive()
    wrongID["root"] = ["id": "other", "webDavUrl": fixture.space.davRoot.absoluteString]
    var wrongPath = fixture.drive()
    wrongPath["root"] = ["id": "root", "webDavUrl": "https://foreign.invalid/dav/spaces/project"]
    var deleted = fixture.drive()
    deleted["root"] = [
      "id": "root", "webDavUrl": fixture.space.davRoot.absoluteString,
      "deleted": ["state": "trashed"],
    ]
    var encrypted = fixture.drive()
    encrypted["@libre.graph.contentType"] = "application/vnd.opencloud.vault"
    var missingType = fixture.drive()
    missingType.removeValue(forKey: "driveType")
    let selections = [
      [wrongID], [wrongPath], [deleted], [encrypted], [missingType], [],
      [fixture.drive(id: "other")],
    ]
    for rows in selections {
      let transport = SpaceMembersRecordingTransport([try fixture.response(["value": rows])])
      do {
        _ = try await Self.client(transport).list(
          in: fixture.space, credential: .bearer("synthetic-token"))
        XCTFail("Unverified Space reached permissions")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testDiscoveryPaginationDuplicatesAndBoundedCollectionsFailClosed() async throws {
    let fixture = SpaceMembersFixtures.self
    let objects: [[String: Any]] = [
      ["value": [fixture.drive()], "@odata.nextLink": "https://foreign.invalid/next"],
      ["value": [fixture.drive(), fixture.drive()]],
      ["value": Array(repeating: fixture.drive(), count: 1_001)],
      ["value": NSNull()],
    ]
    for object in objects {
      let transport = SpaceMembersRecordingTransport([try fixture.response(object)])
      do {
        _ = try await Self.client(transport).list(
          in: fixture.space, credential: .bearer("synthetic-token"))
        XCTFail("Incomplete discovery must not become a successful membership inventory")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testInvalidCapturedInputNeverSendsCredentials() async throws {
    let fixture = SpaceMembersFixtures.self
    let spaces = [
      CloudSpace(id: "..", name: "Invalid", davRoot: fixture.space.davRoot, rootItemID: "root"),
      CloudSpace(
        id: "drive", name: "Foreign",
        davRoot: URL(string: "https://foreign.invalid/dav/spaces/p")!, rootItemID: "root"),
      CloudSpace(
        id: "drive", name: "Vault",
        davRoot: fixture.server.appendingPathComponent("dav/spaces/secret.vault"),
        rootItemID: "root"),
    ]
    for space in spaces {
      let transport = SpaceMembersRecordingTransport([])
      do {
        _ = try await Self.client(transport).list(in: space, credential: .bearer("synthetic-token"))
        XCTFail("Invalid local provenance reached transport")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testCancellationBeforeAndAfterEachAwaitCannotReturnInventory() async throws {
    let fixture = SpaceMembersFixtures.self
    let space = fixture.space
    let credential = AccessCredential.bearer("synthetic-token")
    for cancelAt in 0...2 {
      let transport = SpaceMembersRecordingTransport(
        [
          try fixture.response(["value": [fixture.drive()]]), try fixture.permissions(),
        ], cancelAt: cancelAt)
      let client = Self.client(transport)
      let task = Task { @Sendable in
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.list(in: space, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled inventory must not publish")
      } catch { XCTAssertTrue(error is CancellationError) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testCanonicallyEquivalentDriveIDsCannotSelectAnotherByteIdentity() async throws {
    let fixture = SpaceMembersFixtures.self
    let space = CloudSpace(
      id: "\u{00e9}", name: "Captured", davRoot: fixture.space.davRoot, rootItemID: "root")
    let transport = SpaceMembersRecordingTransport([
      try fixture.response(["value": [fixture.drive(id: "e\u{0301}")]])
    ])
    do {
      _ = try await Self.client(transport).list(in: space, credential: .bearer("synthetic-token"))
      XCTFail("A linguistically equal but byte-distinct drive must not be selected")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    let (requests, _) = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testRootRouteAdmissionRejectsMutationForeignItemQueryCookieAndExtraHeaders() throws {
    let fixture = SpaceMembersFixtures.self
    var request = URLRequest(
      url: try SpaceMembersEndpoint(server: fixture.server, driveID: "drive/a?b#c%ü").url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue("Bearer synthetic-token", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://members.example.test/install/graph/v1beta1/drives/drive%2Fa%3Fb%23c%25%C3%BC/root/permissions"
    )
    XCTAssertNoThrow(try SpaceMembersEndpoint.admit(request, server: fixture.server))
    XCTAssertThrowsError(try EndpointPolicy.validate(try XCTUnwrap(request.url)))
    var variants: [URLRequest] = []
    var changed = request
    changed.httpMethod = "POST"
    variants.append(changed)
    changed = request
    changed.httpBody = Data()
    variants.append(changed)
    changed = request
    changed.httpShouldHandleCookies = true
    variants.append(changed)
    changed = request
    changed.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    variants.append(changed)
    for url in [
      "https://foreign.invalid/install/graph/v1beta1/drives/d/root/permissions",
      "https://members.example.test/graph/v1beta1/drives/d/root/permissions",
      "https://members.example.test/install/graph/v1beta1/drives/d/items/root/permissions",
      "https://members.example.test/install/graph/v1beta1/drives/d/root/permissions?x=1",
      "https://members.example.test/install/graph/v1beta1/drives/%2e%2e/root/permissions",
    ] {
      changed = request
      changed.url = URL(string: url)!
      variants.append(changed)
    }
    for variant in variants {
      XCTAssertThrowsError(try SpaceMembersEndpoint.admit(variant, server: fixture.server))
    }
  }

  func testPermissionsFailureDoesNotRetryOrBecomeEmpty() async throws {
    let fixture = SpaceMembersFixtures.self
    for response in [
      HTTPResponse(status: 302, body: Data()), HTTPResponse(status: 403, body: Data()),
      HTTPResponse(
        status: 200, body: Data(repeating: 32, count: SpaceMembersParser.maximumBytes + 1)),
      HTTPResponse(status: 200, body: Data("{}".utf8), contentRange: "bytes 0-1/2"),
    ] {
      let transport = SpaceMembersRecordingTransport([
        try fixture.response(["value": [fixture.drive()]]), response,
      ])
      do {
        _ = try await Self.client(transport).list(
          in: fixture.space, credential: .bearer("synthetic-token"))
        XCTFail("Failure became an empty inventory")
      } catch { XCTAssertTrue(error is CloudError) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  private static func client(_ transport: SpaceMembersRecordingTransport) -> SpaceMembersClient {
    SpaceMembersClient(
      account: SpaceMembersFixtures.account, metadataTransport: transport,
      permissionsTransport: transport)
  }
}
