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

  func testRetrievePublicLinkUsesOnlyScopedReadsAfterExactOrdinaryLocation() async throws {
    let transport = SearchFixtureTransport([
      sharingCapabilities(), inventory(),
      sharingCapabilities(), SearchFixtures.spaces(),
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
      ]), itemShares(), itemSharesWithURL(),
    ])
    let (snapshot, review) = reviewFixture()
    let scopeChecks = ObservedRequestCounts()

    let link = try await ItemSharingClient(account: account, transport: transport)
      .retrievePublicLinkResource(review, in: snapshot, credential: credential) {
        await scopeChecks.record(await transport.recorded().count)
      }

    XCTAssertEqual(
      link.urlForUserAction().absoluteString, "https://share.example.test/s/synthetic-token")
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod),
      [
        "GET", "GET", "GET", "GET", "REPORT", "GET", "PROPFIND", "GET", "GET", "PROPFIND", "GET",
        "GET",
      ])
    XCTAssertTrue(
      requests.allSatisfy { ["GET", "REPORT", "PROPFIND"].contains($0.httpMethod ?? "") })
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-search-token"
      })
    let observedCounts = await scopeChecks.values
    XCTAssertEqual(observedCounts, Set(0...requests.count))
  }

  func testWithdrawnScopeStopsBeforePublicLinkRetrievalRequest() async throws {
    let transport = SearchFixtureTransport([
      sharingCapabilities(), inventory(),
      sharingCapabilities(), SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row(targetURL.absoluteString, id: targetID)]),
      SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID, name: "Current server name.txt"),
      ]),
    ])
    let (snapshot, review) = reviewFixture()

    do {
      _ = try await ItemSharingClient(account: account, transport: transport)
        .retrievePublicLinkResource(review, in: snapshot, credential: credential) {
          if await transport.recorded().count == 7 { throw CancellationError() }
        }
      XCTFail("A withdrawn scene scope must stop before public-link retrieval.")
    } catch is CancellationError {}
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 7)
    XCTAssertFalse(
      requests.contains {
        $0.url?.path.hasSuffix("/shares") == true && $0.url?.query?.contains("space=") == true
      })
  }

  func testDirectGrantLocateRevalidatesInventoryAndHydratesExactOrdinaryFile() async throws {
    let transport = SearchFixtureTransport([
      sharingCapabilities(), ordinaryInventory(),
      SearchFixtures.capabilities(), SearchFixtures.spaces(),
      SearchFixtures.report([SearchFixtures.row(targetURL.absoluteString, id: targetID)]),
      SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        davRow(targetURL, id: targetID, name: "Current server name.txt"),
      ]),
    ])
    let (snapshot, review) = ordinaryReviewFixture()
    let scopeChecks = ObservedRequestCounts()

    let location = try await ItemSharingClient(account: account, transport: transport)
      .locateAccountShareResource(review, in: snapshot, credential: credential) {
        await scopeChecks.record(await transport.recorded().count)
      }

    XCTAssertEqual(location.item.id, targetID)
    XCTAssertEqual(location.item.name, "Current server name.txt")
    XCTAssertEqual(location.space.id, SearchFixtures.space.id)
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod),
      ["GET", "GET", "GET", "GET", "REPORT", "GET", "PROPFIND"])
    XCTAssertFalse(
      requests.contains { ["POST", "PUT", "PATCH", "DELETE"].contains($0.httpMethod ?? "") })
    let observedCounts = await scopeChecks.values
    XCTAssertEqual(observedCounts, Set(0...requests.count))
  }

  func testDirectGrantLocateRejectsChangedRecipientAndDuplicateResourceID() async throws {
    let (snapshot, review) = ordinaryReviewFixture()
    let changedRecipient = SearchFixtureTransport([
      sharingCapabilities(), ordinaryInventory(recipient: "Replacement recipient"),
    ])
    await assertOrdinaryShareUnlocatable(review, snapshot: snapshot, transport: changedRecipient)
    let changedRequests = await changedRecipient.recorded()
    XCTAssertEqual(changedRequests.count, 2)

    let secondURL = SearchFixtures.otherSpace.davRoot.appendingPathComponent("Plan.txt")
    let ambiguous = SearchFixtureTransport([
      sharingCapabilities(), ordinaryInventory(),
      SearchFixtures.capabilities(),
      SearchFixtures.spaces([SearchFixtures.space, SearchFixtures.otherSpace]),
      SearchFixtures.report([
        SearchFixtures.row(targetURL.absoluteString, id: targetID),
        SearchFixtures.row(secondURL.absoluteString, id: targetID),
      ]),
    ])
    await assertOrdinaryShareUnlocatable(review, snapshot: snapshot, transport: ambiguous)
    let ambiguousRequests = await ambiguous.recorded()
    XCTAssertEqual(ambiguousRequests.count, 5)
  }

  func testDirectGrantLocateRejectsWrongNodeTypeEncryptedDAVAndWithdrawnScope() async throws {
    let (snapshot, review) = ordinaryReviewFixture()
    let wrongType = SearchFixtureTransport([
      sharingCapabilities(), ordinaryInventory(), SearchFixtures.capabilities(),
      SearchFixtures.spaces(),
      SearchFixtures.report([
        SearchFixtures.row(targetURL.absoluteString, id: targetID, folder: true)
      ]),
    ])
    await assertOrdinaryShareUnlocatable(review, snapshot: snapshot, transport: wrongType)

    let encrypted = SearchFixtureTransport([
      sharingCapabilities(), ordinaryInventory(), SearchFixtures.capabilities(),
      SearchFixtures.spaces(),
      SearchFixtures.report([
        SearchFixtures.row(targetURL.absoluteString, id: targetID)
      ]), SearchFixtures.spaces(),
      listing([
        davRow(SearchFixtures.space.davRoot, id: "root-id", folder: true),
        encryptedDAVRow(targetURL, id: targetID),
      ]),
    ])
    await assertOrdinaryShareUnlocatable(review, snapshot: snapshot, transport: encrypted)

    let withdrawn = SearchFixtureTransport([
      sharingCapabilities(), ordinaryInventory(), SearchFixtures.capabilities(),
      SearchFixtures.spaces(),
      SearchFixtures.report([
        SearchFixtures.row(targetURL.absoluteString, id: targetID)
      ]),
    ])
    do {
      _ = try await ItemSharingClient(account: account, transport: withdrawn)
        .locateAccountShareResource(review, in: snapshot, credential: credential) {
          if await withdrawn.recorded().count == 5 { throw CancellationError() }
        }
      XCTFail("A withdrawn account/scene scope reached DAV hydration.")
    } catch is CancellationError {}
    let withdrawnRequests = await withdrawn.recorded()
    XCTAssertEqual(withdrawnRequests.count, 5)
  }

  func testDirectGrantLocateEligibilityRequiresOrdinaryExactUserOrGroupAndSafeName() {
    let (_, review) = ordinaryReviewFixture()
    XCTAssertTrue(review.canLocateOrdinaryShareResource)
    let nonOrdinary = details(
      identity: ordinaryIdentity(ordinary: false), path: "/Plans/Plan.txt", recipient: "Alice")
    let unknownKind = details(
      identity: ordinaryIdentity(kind: .unsupported(99)), path: "/Plans/Plan.txt",
      recipient: "Alice")
    let unsafePath = details(
      identity: ordinaryIdentity(), path: "https://other.test/Plan.txt", recipient: "Alice")
    XCTAssertFalse(nonOrdinary.canLocateOrdinaryShareResource)
    XCTAssertFalse(unknownKind.canLocateOrdinaryShareResource)
    XCTAssertFalse(unsafePath.canLocateOrdinaryShareResource)
  }

  func testDirectGrantLocateTransportFailureStopsWithoutFallback() async throws {
    let transport = SearchFixtureTransport([sharingCapabilities()])
    let (snapshot, review) = ordinaryReviewFixture()

    do {
      _ = try await ItemSharingClient(account: account, transport: transport)
        .locateAccountShareResource(review, in: snapshot, credential: credential)
      XCTFail("A failed inventory transport must not produce a location.")
    } catch let error as CloudError {
      XCTAssertEqual(error, .network)
    } catch {
      XCTFail("Unexpected transport failure: \(error)")
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
    XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" })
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

  private func assertOrdinaryShareUnlocatable(
    _ review: AccountShareInventoryDetails, snapshot: AccountShareInventory,
    transport: SearchFixtureTransport, file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await ItemSharingClient(account: account, transport: transport)
        .locateAccountShareResource(review, in: snapshot, credential: credential)
      XCTFail("An unproved direct-share location was returned.", file: file, line: line)
    } catch let error as ItemSharingError {
      XCTAssertEqual(error, .inventoryRowUnavailable, file: file, line: line)
    } catch is CloudError {
      // SearchHydrator reports encrypted or stale canonical DAV evidence as a typed refusal.
    } catch is SearchHydrationError {
      // A canonical resource that is encrypted or stale must stop before a location is returned.
    } catch {
      XCTFail("Unexpected direct-share location error: \(error)", file: file, line: line)
    }
  }

  private func ordinaryReviewFixture() -> (AccountShareInventory, AccountShareInventoryDetails) {
    let identity = ordinaryIdentity()
    let row = AccountShareInventoryRow(
      id: UUID(), kind: .user, path: "/Plans/Plan.txt", recipientName: "Alice",
      label: nil, expiration: nil, wireShareID: identity.shareID,
      exactIdentity: identity, verifiedPermissions: .recognizedBits(1))
    let snapshot = AccountShareInventory(accountID: account.id, server: account.server, rows: [row])
    let reviewed = AccountShareInventoryRow(
      id: row.id, kind: row.kind, path: row.path, recipientName: row.recipientName,
      label: row.label, expiration: row.expiration, wireShareID: identity.shareID,
      exactIdentity: nil, verifiedPermissions: .unspecified)
    return (
      snapshot,
      AccountShareInventoryDetails(
        row: reviewed, permissions: .recognizedBits(1), grantIdentity: identity)
    )
  }

  private func ordinaryIdentity(
    kind: ItemShareKind = .user, ordinary: Bool = true
  ) -> AccountShareInventoryIdentity {
    AccountShareInventoryIdentity(
      accountID: Data(account.id.utf8), server: Data(account.server.absoluteString.utf8),
      shareID: Data(shareID.utf8), resourceID: Data(targetID.utf8), kind: kind,
      recipientID: Data("alice-id".utf8), ordinaryRecipient: ordinary, isFolder: false)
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
      id: UUID(), kind: identity.kind, path: path,
      recipientName: identity.kind == .user || identity.kind == .group ? "Alice" : nil,
      label: nil, expiration: nil, wireShareID: identity.shareID,
      exactIdentity: nil, verifiedPermissions: .unspecified)
    return AccountShareInventoryDetails(
      row: row, permissions: .recognizedBits(1), grantIdentity: identity)
  }

  private func details(
    identity: AccountShareInventoryIdentity, path: String?, recipient: String?
  ) -> AccountShareInventoryDetails {
    let row = AccountShareInventoryRow(
      id: UUID(), kind: identity.kind, path: path, recipientName: recipient,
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

  private func ordinaryInventory(
    resourceID: String? = nil, recipient: String = "Alice"
  ) -> HTTPResponse {
    let source = resourceID ?? targetID
    return SearchFixtures.json(
      """
      {"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK","totalitems":"1"},"data":[{"id":"\(shareID)","share_type":0,"item_source":"\(source)","path":"/Plans/Plan.txt","item_type":"file","permissions":1,"share_with":"alice-id","share_with_displayname":"\(recipient)","share_with_user_type":0}]}}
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

  private func itemSharesWithURL() -> HTTPResponse {
    SearchFixtures.json(
      """
      {"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK","totalitems":"1"},"data":[{"id":"\(shareID)","share_type":3,"item_source":"\(targetID)","path":"/Plans/Plan.txt","item_type":"file","permissions":1,"name":"Reviewed link","url":"https://share.example.test/s/synthetic-token"}]}}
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

  private func encryptedDAVRow(_ url: URL, id: String) -> String {
    """
    <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
    <oc:fileid>\(id)</oc:fileid><oc:name>Plan.txt</oc:name>
    <d:resourcetype/><d:getcontentlength>12</d:getcontentlength>
    <d:getetag>&quot;v1&quot;</d:getetag><v:integrity-id>encrypted-root</v:integrity-id>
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
