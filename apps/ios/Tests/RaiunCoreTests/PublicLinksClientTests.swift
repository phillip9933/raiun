import Foundation
import XCTest

@testable import RaiunCore

private actor PublicLinkRecordingTransport: HTTPTransport {
  enum Reply: Sendable {
    case response(HTTPResponse)
    case failure
    case cancelled
  }

  private var replies: [Reply]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAt: Int?

  init(_ replies: [Reply], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    switch replies.removeFirst() {
    case .response(let response): return response
    case .failure: throw CloudError.network
    case .cancelled: throw CancellationError()
    }
  }

  func recorded() -> [URLRequest] { requests }
  func limits() -> [Int] { bounds }
}

@MainActor
final class PublicLinksClientTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self

  func testCreateHydratesThenSendsProtectedViewOnlyFormAndReturnsOnlyIdentifier() async throws {
    let item = fixture.item(id: "storage$id!/A+B & ?#=%2F")
    let metadata = PublicLinkRecordingTransport(inspection(item))
    let actions = PublicLinkRecordingTransport([.response(fixture.ocs(link(source: item.id)))])
    let acknowledgement = try await client(metadata, actions).create(
      .init(label: "Review + é", password: " secret+&= ", expiryString: "2099-01-02"),
      for: item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(acknowledgement.shareID, "share/id")
    let reads = await metadata.recorded()
    XCTAssertEqual(reads.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
    let writes = await actions.recorded()
    XCTAssertEqual(writes.count, 1)
    let request = try XCTUnwrap(writes.first)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.url?.path, "/ocs/v2.php/apps/files_sharing/api/v1/shares")
    XCTAssertEqual(request.url?.query, "format=json")
    XCTAssertEqual(
      request.httpBody,
      PublicLinkActionPolicy.form([
        "space": item.id, "shareType": "3", "permissions": "1", "name": "Review + é",
        "password": " secret+&= ", "expireDate": "2099-01-02",
      ]))
    let limits = await actions.limits()
    XCTAssertEqual(limits, [64 * 1_024])
    XCTAssertFalse(String(describing: acknowledgement).contains("private-public-token"))
    XCTAssertFalse(String(describing: acknowledgement).contains("private-password"))
  }

  func testExplicitRetrieveUsesFreshResourceScopeAndCanReturnConfiguredPublicHost() async throws {
    let item = fixture.item(id: "storage$A+B")
    var share = link(source: item.id)
    share["url"] = "https://public.example.test/s/private-token"
    let metadata = PublicLinkRecordingTransport(
      inspection(item, rows: [share]) + [.response(fixture.ocs([share]))])
    let actions = PublicLinkRecordingTransport([])
    let result = try await client(metadata, actions).retrieve(
      shareID: "share/id", for: item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(
      result.urlForUserAction().absoluteString, "https://public.example.test/s/private-token")
    XCTAssertFalse(String(reflecting: result).contains("private-token"))
    let requests = await metadata.recorded()
    XCTAssertEqual(requests.count, 5)
    let parts = try XCTUnwrap(
      URLComponents(url: requests.last!.url!, resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.queryItems?.last, URLQueryItem(name: "space", value: item.id))
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
    let writes = await actions.recorded()
    XCTAssertTrue(writes.isEmpty)
  }

  func testRevokeVerifiesDirectKnownRoleAndEncodesShareIDAsOneComponent() async throws {
    let item = fixture.item()
    let metadata = PublicLinkRecordingTransport(inspection(item, rows: [link()]))
    let actions = PublicLinkRecordingTransport([.response(fixture.ocs([]))])
    let result = try await client(metadata, actions).revoke(
      shareID: "share/id", for: item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(result.shareID, "share/id")
    let requests = await actions.recorded()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "DELETE")
    XCTAssertNil(requests.first?.httpBody)
    XCTAssertEqual(
      requests.first?.url?.absoluteString,
      "https://cloud.example.test/ocs/v2.php/apps/files_sharing/api/v1/shares/share%2Fid?format=json"
    )
  }

  func testRevaPublicLinkRevokeNilDataAcknowledgementStillRequiresRefresh() async throws {
    let item = fixture.item()
    let metadata = PublicLinkRecordingTransport(inspection(item, rows: [link()]))
    let actions = PublicLinkRecordingTransport([.response(fixture.ocs(NSNull()))])
    let result = try await client(metadata, actions).revoke(
      shareID: "share/id", for: item, in: fixture.space, credential: fixture.credential)

    XCTAssertEqual(result.shareID, "share/id")
    let writes = await actions.recorded()
    XCTAssertEqual(writes.count, 1)
    XCTAssertEqual(writes.first?.httpMethod, "DELETE")
    XCTAssertNil(writes.first?.httpBody)
    let reads = await metadata.recorded()
    XCTAssertEqual(reads.count, 4)
  }

  func testInheritedUnknownMissingAndMismatchedLinksNeverReachActionTransport() async throws {
    var unknownKind = link()
    unknownKind.removeValue(forKey: "item_type")
    let cases = [
      [], [link(source: "ancestor")], [link(permissions: 31)], [link(type: 0)],
      [unknownKind], [link(id: "different")],
    ]
    for rows in cases {
      let metadata = PublicLinkRecordingTransport(inspection(fixture.item(), rows: rows))
      let actions = PublicLinkRecordingTransport([])
      do {
        _ = try await client(metadata, actions).revoke(
          shareID: "share/id", for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("Unverified link reached revoke")
      } catch { XCTAssertEqual(error as? PublicLinkError, .unverifiedShare) }
      let requests = await actions.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testExplicitRetrievalRechecksAssociationKindRoleAndURLInItsOwnResponse() async throws {
    var insecure = link()
    insecure["url"] = "http://public.example.test/s/token"
    var credentials = link()
    credentials["url"] = "https://user:password@public.example.test/s/token"
    var missing = link()
    missing.removeValue(forKey: "url")
    for rows in [
      [link(source: "other")], [link(permissions: 31)], [link(type: 0)], [insecure], [credentials],
      [missing], [link(), link()],
    ] {
      let metadata = PublicLinkRecordingTransport(
        inspection(fixture.item(), rows: [link()]) + [.response(fixture.ocs(rows))])
      let actions = PublicLinkRecordingTransport([])
      do {
        _ = try await client(metadata, actions).retrieve(
          shareID: "share/id", for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("Invalid fresh metadata exposed a public URL")
      } catch {
        XCTAssertTrue(error is PublicLinkError || error is CloudError)
        XCTAssertFalse(String(describing: error).contains("private-public-token"))
      }
      let writes = await actions.recorded()
      XCTAssertTrue(writes.isEmpty)
    }
  }

  func testAfterSendNetworkCancellationMalformedAndServerFailuresAreUncertainWithoutRetry()
    async throws
  {
    var wrong = link(source: "replacement")
    wrong["password"] = "private-password"
    let replies: [PublicLinkRecordingTransport.Reply] = [
      .failure, .cancelled, .response(HTTPResponse(status: 500, body: Data())),
      .response(HTTPResponse(status: 302, body: Data())),
      .response(HTTPResponse(status: 200, body: Data("private-server-secret".utf8))),
      .response(fixture.ocs(wrong)), .response(fixture.ocs(link(permissions: 3))),
      .response(fixture.ocs(link(), extraMeta: ["next": "/more"])),
      .response(HTTPResponse(status: 200, body: Data(repeating: 32, count: 64 * 1_024 + 1))),
    ]
    for reply in replies {
      let metadata = PublicLinkRecordingTransport(inspection(fixture.item()))
      let actions = PublicLinkRecordingTransport([reply])
      do {
        _ = try await client(metadata, actions).create(
          .init(password: "valid"), for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("A possibly sent action was reported successful")
      } catch {
        XCTAssertEqual(error as? PublicLinkError, .outcomeUncertain)
        XCTAssertFalse(error.localizedDescription.contains("private"))
      }
      let requests = await actions.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testKnownHTTPAndOCSRejectionsAreRedacted() async throws {
    for response in [
      HTTPResponse(status: 403, body: Data("private-denial".utf8)),
      fixture.ocs([], status: 403, message: "private-denial"),
    ] {
      let metadata = PublicLinkRecordingTransport(inspection(fixture.item()))
      let actions = PublicLinkRecordingTransport([.response(response)])
      do {
        _ = try await client(metadata, actions).create(
          .init(password: "valid"), for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("A rejected action succeeded")
      } catch {
        XCTAssertEqual(error as? PublicLinkError, .serverRejected(403))
        XCTAssertFalse(error.localizedDescription.contains("private-denial"))
      }
    }
  }

  func testRevokeRequiresOCSEmptySuccessRatherThanGraph204OrUnexpectedRows() async throws {
    for response in [
      HTTPResponse(status: 204, body: Data()), fixture.ocs([link()]), fixture.ocs([:]),
    ] {
      let metadata = PublicLinkRecordingTransport(inspection(fixture.item(), rows: [link()]))
      let actions = PublicLinkRecordingTransport([.response(response)])
      do {
        _ = try await client(metadata, actions).revoke(
          shareID: "share/id", for: fixture.item(), in: fixture.space,
          credential: fixture.credential)
        XCTFail("An invalid revoke response succeeded")
      } catch { XCTAssertEqual(error as? PublicLinkError, .outcomeUncertain) }
    }
  }

  func testInvalidPasswordEncryptedInputAndStaleIdentityCannotSendActions() async throws {
    let empty = PublicLinkRecordingTransport([])
    let actions = PublicLinkRecordingTransport([])
    do {
      _ = try await client(empty, actions).create(
        .init(password: " "), for: fixture.item(), in: fixture.space, credential: fixture.credential
      )
      XCTFail("Blank password accepted")
    } catch { XCTAssertEqual(error as? PublicLinkError, .passwordRequired) }
    do {
      _ = try await client(empty, actions).create(
        .init(password: "valid"), for: fixture.item(encrypted: true), in: fixture.space,
        credential: fixture.credential)
      XCTFail("Encrypted source accepted")
    } catch { XCTAssertEqual(error as? CloudError, .vaultUnsupported) }
    let reads = await empty.recorded()
    XCTAssertTrue(reads.isEmpty)
    let stale = PublicLinkRecordingTransport([
      .response(capability()), .response(fixture.discovery()),
      .response(
        fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "replacement")])),
    ])
    do {
      _ = try await client(stale, actions).create(
        .init(password: "valid"), for: fixture.item(), in: fixture.space,
        credential: fixture.credential)
      XCTFail("Stale source accepted")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
    let writes = await actions.recorded()
    XCTAssertTrue(writes.isEmpty)
  }

  func testCancellationAfterAdmissionReadStopsBeforeSendAndAfterSendIsUncertain() async throws {
    let metadata = PublicLinkRecordingTransport(inspection(fixture.item()), cancelAt: 4)
    let actions = PublicLinkRecordingTransport([])
    let before = Task {
      try await self.client(metadata, actions).create(
        .init(password: "valid"), for: self.fixture.item(), in: self.fixture.space,
        credential: self.fixture.credential)
    }
    do {
      _ = try await before.value
      XCTFail("Cancelled admission continued")
    } catch { XCTAssertTrue(error is CancellationError) }
    let unsent = await actions.recorded()
    XCTAssertTrue(unsent.isEmpty)
    let fresh = PublicLinkRecordingTransport(inspection(fixture.item()))
    let sent = PublicLinkRecordingTransport([.response(fixture.ocs(link()))], cancelAt: 1)
    let after = Task {
      try await self.client(fresh, sent).create(
        .init(password: "valid"), for: self.fixture.item(), in: self.fixture.space,
        credential: self.fixture.credential)
    }
    do {
      _ = try await after.value
      XCTFail("Post-send cancellation became success")
    } catch { XCTAssertEqual(error as? PublicLinkError, .outcomeUncertain) }
  }

  private func client(_ metadata: any HTTPTransport, _ actions: any HTTPTransport)
    -> PublicLinksClient
  {
    PublicLinksClient(
      account: fixture.account, metadataTransport: metadata, actionTransport: actions)
  }

  private func inspection(_ item: CloudItem, rows: [[String: Any]] = [])
    -> [PublicLinkRecordingTransport.Reply]
  {
    [
      .response(capability()), .response(fixture.discovery()),
      .response(
        fixture.listing([
          fixture.rootRow(), fixture.row(item.url, id: item.id, folder: item.isFolder),
        ])),
      .response(fixture.ocs(rows)),
    ]
  }

  private func capability() -> HTTPResponse {
    fixture.capability([
      "api_enabled": true,
      "public": [
        "enabled": true, "password": ["enforced": false], "expire_date": ["enabled": true],
      ],
    ])
  }

  private func link(
    id: String = "share/id", source: String = "target", type: Int = 3, permissions: Int = 1
  ) -> [String: Any] {
    fixture.share(id: id, source: source, type: type, permissions: permissions)
  }
}
