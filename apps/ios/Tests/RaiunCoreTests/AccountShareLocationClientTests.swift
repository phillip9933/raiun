import Foundation
import XCTest

@testable import RaiunCore

final class AccountShareLocationClientTests: XCTestCase {
  private let account = SearchFixtures.account
  private let credential = SearchFixtures.credential
  private let targetID = "exact-resource-id"
  private let shareID = "exact-share-id"
  private var targetURL: URL { SearchFixtures.space.davRoot.appendingPathComponent("Plan.txt") }

  func testLocateFiltersByExactResourceIDThenHydratesCanonicalItem() async throws {
    let otherURL = SearchFixtures.space.davRoot.appendingPathComponent("Other/Plan.txt")
    let transport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(),
      SearchFixtures.capabilities(), SearchFixtures.spaces(),
      SearchFixtures.report([
        SearchFixtures.row(otherURL.absoluteString, id: "same-name-other-id"),
        SearchFixtures.row(targetURL.absoluteString, id: targetID),
      ]),
      SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID, name: "Current server name.txt"),
      ]),
    ])
    let (snapshot, review) = reviewFixture()
    let scopeChecks = ObservedRequestCounts()

    let location = try await ItemSharingClient(account: account, transport: transport)
      .locatePublicLinkResource(review, in: snapshot, credential: credential) {
        let requestCount = await transport.recorded().count
        await scopeChecks.record(requestCount)
      }

    XCTAssertEqual(location.item.id, targetID)
    XCTAssertEqual(location.item.name, "Current server name.txt")
    XCTAssertEqual(location.space.id, SearchFixtures.space.id)
    XCTAssertEqual(location.parentFolder, SearchFixtures.space.davRoot)
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod), ["GET", "GET", "GET", "GET", "REPORT", "GET", "PROPFIND"])
    let observed = await scopeChecks.values
    XCTAssertEqual(observed, Set(0...requests.count))
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-search-token"
      })
  }

  func testMissingExactIDFailsBeforeDAVHydration() async throws {
    let transport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(),
      SearchFixtures.capabilities(), SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row(targetURL.absoluteString, id: "different-id")]),
    ])
    let (snapshot, review) = reviewFixture()

    await assertUnlocatable(review, snapshot: snapshot, transport: transport)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 5)
  }

  func testReusedShareIDForDifferentResourceFailsBeforeSearch() async throws {
    let transport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(resourceID: "replacement-resource-id"),
    ])
    let (snapshot, review) = reviewFixture()

    await assertUnlocatable(review, snapshot: snapshot, transport: transport)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
  }

  func testDuplicateExactIDsAcrossSpacesFailBeforeDAVHydration() async throws {
    let secondURL = SearchFixtures.otherSpace.davRoot.appendingPathComponent("Another/Plan.txt")
    let transport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(),
      SearchFixtures.capabilities(),
      SearchFixtures.spaces([SearchFixtures.space, SearchFixtures.otherSpace]),
      SearchFixtures.report([
        SearchFixtures.row(targetURL.absoluteString, id: targetID),
        SearchFixtures.row(secondURL.absoluteString, id: targetID),
      ]),
    ])
    let (snapshot, review) = reviewFixture()

    await assertUnlocatable(review, snapshot: snapshot, transport: transport)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 5)
  }

  func testCappedSearchCannotEstablishUniqueMatch() async throws {
    let rows = (0..<51).map { index in
      SearchFixtures.row(
        SearchFixtures.space.davRoot.appendingPathComponent("Plan-\(index).txt").absoluteString,
        id: index == 0 ? targetID : "other-\(index)")
    }
    let transport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(),
      SearchFixtures.capabilities(), SearchFixtures.spaces(), SearchFixtures.report(rows),
    ])
    let (snapshot, review) = reviewFixture()

    await assertUnlocatable(review, snapshot: snapshot, transport: transport)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 5)
  }

  func testTypeMismatchAndWithdrawnScopeBothStopBeforeHydration() async throws {
    let wrongType = SearchFixtures.row(targetURL.absoluteString, id: targetID, folder: true)
    let wrongTypeTransport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(), SearchFixtures.capabilities(),
      SearchFixtures.spaces(), SearchFixtures.report([wrongType]),
    ])
    let (snapshot, review) = reviewFixture()
    await assertUnlocatable(review, snapshot: snapshot, transport: wrongTypeTransport)
    let wrongTypeRequests = await wrongTypeTransport.recorded()
    XCTAssertEqual(wrongTypeRequests.count, 5)

    let withdrawnTransport = SearchFixtureTransport([
      SearchFixtures.capabilities(), inventory(), SearchFixtures.capabilities(),
      SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row(targetURL.absoluteString, id: targetID)]),
    ])
    do {
      _ = try await ItemSharingClient(account: account, transport: withdrawnTransport)
        .locatePublicLinkResource(review, in: snapshot, credential: credential) {
          if await withdrawnTransport.recorded().count == 5 { throw CancellationError() }
        }
      XCTFail("A withdrawn scene scope reached DAV hydration.")
    } catch is CancellationError {}
    let withdrawnRequests = await withdrawnTransport.recorded()
    XCTAssertEqual(withdrawnRequests.count, 5)
  }

  func testPublicLinkRevocationLocatesExactResourceThenConfirmsFreshAbsence() async throws {
    let metadata = SearchFixtureTransport([
      sharingCapabilities(), inventory(),
      sharingCapabilities(),
      SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row(targetURL.absoluteString, id: targetID)]),
      SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID, name: "Current server name.txt"),
      ]),
      sharingCapabilities(), SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID, name: "Current server name.txt"),
      ]), itemShares(), sharingCapabilities(), emptyInventory(),
    ])
    let actions = SearchFixtureTransport([ocs(NSNull())])
    let (snapshot, review) = reviewFixture()

    let remaining = try await ItemSharingClient(
      account: account, transport: metadata, actionTransport: actions
    ).revokePublicLinkResource(review, in: snapshot, credential: credential)

    XCTAssertTrue(remaining.rows.isEmpty)
    let writes = await actions.recorded()
    XCTAssertEqual(writes.count, 1)
    XCTAssertEqual(writes[0].httpMethod, "DELETE")
    XCTAssertEqual(
      writes[0].url?.absoluteString,
      "https://cloud.example.test/ocs/v2.php/apps/files_sharing/api/v1/shares/\(shareID)?format=json"
    )
    let reads = await metadata.recorded()
    XCTAssertEqual(reads.filter { $0.httpMethod == "REPORT" }.count, 1)
    XCTAssertEqual(reads.filter { $0.httpMethod == "PROPFIND" }.count, 2)
    XCTAssertEqual(reads.last?.url?.query, "format=json")
  }

  func testAmbiguousPublicLinkLocationCannotDispatchRevoke() async throws {
    let secondURL = SearchFixtures.otherSpace.davRoot.appendingPathComponent("Plan.txt")
    let metadata = SearchFixtureTransport([
      sharingCapabilities(), inventory(), sharingCapabilities(),
      SearchFixtures.spaces([SearchFixtures.space, SearchFixtures.otherSpace]),
      SearchFixtures.report([
        SearchFixtures.row(targetURL.absoluteString, id: targetID),
        SearchFixtures.row(secondURL.absoluteString, id: targetID),
      ]),
    ])
    let actions = SearchFixtureTransport([])
    let (snapshot, review) = reviewFixture()

    do {
      _ = try await ItemSharingClient(
        account: account, transport: metadata, actionTransport: actions
      ).revokePublicLinkResource(review, in: snapshot, credential: credential)
      XCTFail("An ambiguous resource location must not reach link revocation.")
    } catch let error as ItemSharingError {
      XCTAssertEqual(error, .inventoryRowUnavailable)
    } catch {
      XCTFail("Unexpected location failure: \(error)")
    }
    let writes = await actions.recorded()
    let requests = await metadata.recorded()
    XCTAssertTrue(writes.isEmpty)
    XCTAssertEqual(requests.count, 5)
  }

  func testAcknowledgedPublicLinkRevokeStillRequiresFreshInventoryAbsence() async throws {
    let metadata = SearchFixtureTransport([
      sharingCapabilities(), inventory(),
      sharingCapabilities(), SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row(targetURL.absoluteString, id: targetID)]),
      SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID),
      ]),
      sharingCapabilities(), SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID),
      ]), itemShares(), sharingCapabilities(), inventory(),
    ])
    let actions = SearchFixtureTransport([ocs(NSNull())])
    let (snapshot, review) = reviewFixture()

    do {
      _ = try await ItemSharingClient(
        account: account, transport: metadata, actionTransport: actions
      ).revokePublicLinkResource(review, in: snapshot, credential: credential)
      XCTFail("An acknowledged revoke still present in fresh inventory is uncertain.")
    } catch let error as PublicLinkError {
      XCTAssertEqual(error, .outcomeUncertain)
    } catch {
      XCTFail("Unexpected revocation failure: \(error)")
    }

    let writes = await actions.recorded()
    XCTAssertEqual(writes.count, 1)
    XCTAssertEqual(writes.first?.httpMethod, "DELETE")
  }

  func testReviewEligibilityRequiresPublicTypeKnownKindAndSafeNameSeed() {
    let (snapshot, review) = reviewFixture()
    XCTAssertTrue(review.canLocatePublicLinkResource)
    XCTAssertTrue(review.canRevokePublicLink)
    XCTAssertTrue(snapshot.rows[0].canOpenDetails)

    let unknownKind = details(
      identity: AccountShareInventoryIdentity(
        accountID: Data(account.id.utf8), server: Data(account.server.absoluteString.utf8),
        shareID: Data(shareID.utf8), resourceID: Data(targetID.utf8), kind: .publicLink,
        recipientID: nil, ordinaryRecipient: false, isFolder: nil), path: "/Plan.txt")
    XCTAssertFalse(unknownKind.canLocatePublicLinkResource)
    XCTAssertFalse(unknownKind.canRevokePublicLink)
    let unsafeName = details(identity: identity(), path: "https://example.test/Plan.txt")
    XCTAssertFalse(unsafeName.canLocatePublicLinkResource)
    XCTAssertFalse(unsafeName.canRevokePublicLink)
  }

  private func assertUnlocatable(
    _ review: AccountShareInventoryDetails, snapshot: AccountShareInventory,
    transport: SearchFixtureTransport, file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await ItemSharingClient(account: account, transport: transport)
        .locatePublicLinkResource(review, in: snapshot, credential: credential)
      XCTFail("An unproved resource location was returned.", file: file, line: line)
    } catch let error as ItemSharingError {
      XCTAssertEqual(error, .inventoryRowUnavailable, file: file, line: line)
    } catch {
      XCTFail("Unexpected error: \(error)", file: file, line: line)
    }
  }

  private func reviewFixture() -> (AccountShareInventory, AccountShareInventoryDetails) {
    let identity = identity()
    let row = AccountShareInventoryRow(
      id: UUID(), kind: .publicLink, path: "/Plans/Plan.txt", recipientName: nil,
      label: "Reviewed link", expiration: nil, wireShareID: identity.shareID,
      exactIdentity: identity, verifiedPermissions: .recognizedBits(1))
    let snapshot = AccountShareInventory(
      accountID: account.id, server: account.server, rows: [row])
    let sanitized = AccountShareInventoryRow(
      id: UUID(), kind: .publicLink, path: row.path, recipientName: nil,
      label: row.label, expiration: row.expiration, wireShareID: identity.shareID,
      exactIdentity: nil, verifiedPermissions: .unspecified)
    return (
      snapshot,
      AccountShareInventoryDetails(
        row: sanitized, permissions: .recognizedBits(1), grantIdentity: identity)
    )
  }

  private func identity() -> AccountShareInventoryIdentity {
    AccountShareInventoryIdentity(
      accountID: Data(account.id.utf8), server: Data(account.server.absoluteString.utf8),
      shareID: Data(shareID.utf8), resourceID: Data(targetID.utf8), kind: .publicLink,
      recipientID: nil, ordinaryRecipient: false, isFolder: false)
  }

  private func details(
    identity: AccountShareInventoryIdentity, path: String?
  ) -> AccountShareInventoryDetails {
    let row = AccountShareInventoryRow(
      id: UUID(), kind: .publicLink, path: path, recipientName: nil,
      label: nil, expiration: nil, wireShareID: identity.shareID,
      exactIdentity: nil, verifiedPermissions: .unspecified)
    return AccountShareInventoryDetails(
      row: row, permissions: .recognizedBits(1), grantIdentity: identity)
  }

  private func inventory(resourceID: String? = nil) -> HTTPResponse {
    let source = resourceID ?? targetID
    return SearchFixtures.json(
      """
      {"ocs":{"meta":{"status": "ok", "statuscode": 100, "message": "OK", "totalitems": "1"},"data":[{"id":"\(shareID)","share_type":3,"item_source":"\(source)","path":"/Plans/Plan.txt","item_type":"file","permissions":1,"name":"Reviewed link"}]}}
      """)
  }

  private func emptyInventory() -> HTTPResponse {
    SearchFixtures.json(
      """
      {"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK","totalitems":"0"},"data":[]}}
      """)
  }

  private func itemShares() -> HTTPResponse {
    SearchFixtures.json(
      """
      {"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK","totalitems":"1"},"data":[{"id":"\(shareID)","share_type":3,"item_source":"\(targetID)","path":"/Plans/Plan.txt","item_type":"file","permissions":1,"name":"Reviewed link"}]}}
      """)
  }

  private func sharingCapabilities() -> HTTPResponse {
    SearchFixtures.json(
      """
      {"ocs":{"meta":{"statuscode":100},"data":{"capabilities":{"dav":{"reports":["search-files"]},"files_sharing":{"api_enabled":true,"public":{"enabled":true,"password":{"enforced":false},"expire_date":{"enabled":true,"enforced":false}}}}}}}
      """)
  }

  private func ocs(_ data: Any) -> HTTPResponse {
    let body = try! JSONSerialization.data(withJSONObject: [
      "ocs": ["meta": ["status": "ok", "statuscode": 100, "message": "OK"], "data": data]
    ])
    return HTTPResponse(status: 200, body: body)
  }

  private func listing(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(
      status: 207,
      body: Data(
        "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows.joined())</d:multistatus>"
          .utf8))
  }

  private func davRow(
    _ url: URL, id: String, folder: Bool = false, name: String? = nil
  ) -> String {
    """
    <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
    <oc:fileid>\(id)</oc:fileid><oc:name>\(name ?? url.lastPathComponent)</oc:name>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id/>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }
}

private actor ObservedRequestCounts {
  private(set) var values = Set<Int>()

  func record(_ count: Int) { values.insert(count) }
}

extension SearchFixtures {
  fileprivate static func capabilities() -> HTTPResponse {
    json(
      """
      {"ocs":{"meta":{"statuscode":100},"data":{"capabilities":{"dav":{"reports":["search-files"]},"files_sharing":{"api_enabled":true,"public":{"enabled":true,"password":{"enforced":false},"expire_date":{"enabled":true,"enforced":false}}}}}}}
      """)
  }
}
