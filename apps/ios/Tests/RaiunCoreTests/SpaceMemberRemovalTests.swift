import Foundation
import XCTest

@testable import RaiunCore

private actor RemovalTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private(set) var requests: [URLRequest] = []
  private(set) var limits: [Int] = []
  private var scopeChecks = 0

  init(_ replies: [HTTPResponse]) { self.replies = replies }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }

  func requireCurrent(expireOn check: Int) throws {
    scopeChecks += 1
    if scopeChecks >= check { throw CancellationError() }
  }
}

final class SpaceMemberRemovalTests: XCTestCase {
  private typealias Fixture = SpaceMembersFixtures
  private static let viewer = "a8d5fe5e-96e3-418d-825b-534dbdf22b99"
  private static let action = "libre.graph/driveItem/permissions/delete"
  private static let credential = AccessCredential.bearer("synthetic-token")
  private static let driveURL = Fixture.server.appendingPathComponent("graph/v1.0/me/drives")
  private static let permissionsURL = URL(
    string: Fixture.server.absoluteString + "/graph/v1beta1/drives/space%21root/root/permissions")!
  private static let deleteURL = URL(string: permissionsURL.absoluteString + "/grant")!

  func testPreparationRequiresExplicitDeleteActionAndOneUnambiguousOrdinaryGrant() async throws {
    var inherited = Self.member()
    inherited["inheritedFrom"] = ["id": "another-item"]
    var ambiguous = Self.member()
    ambiguous["grantedToV2"] = [
      "group": ["id": "identity"], "siteUser": ["id": "another-identity"],
    ]
    var manager = Self.member()
    manager["roles"] = ["312c0871-5ef7-4b3a-85b6-0e4074c64049"]
    let legacyUser = Fixture.member()
    let responses = try [
      Self.permissions([Self.member()], action: nil),
      Self.permissions([inherited]),
      Self.permissions([ambiguous]),
      Self.permissions([manager], roleID: "312c0871-5ef7-4b3a-85b6-0e4074c64049"),
      Self.permissions([legacyUser], roleID: Fixture.viewer),
      Self.permissions([Self.member(), Self.member(id: "duplicate-grant")]),
      Self.permissions([Self.member(), ["link": ["type": "view"]]]),
    ]
    for response in responses {
      let transport = RemovalTransport([try Self.discovery(), response])
      let listing = try await Self.client(transport).list(
        in: Fixture.space, credential: Self.credential)
      XCTAssertThrowsError(try listing.prepareRemoval(permissionID: "grant")) {
        XCTAssertEqual($0 as? SpaceMemberRemovalError, .unavailable)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "GET"])
    }
  }

  func testChangedRecipientAndWithdrawnActionStopBeforeDispatch() async throws {
    let removal = try await Self.plan()
    var changed = Self.member()
    changed["grantedToV2"] = ["group": ["id": "changed-identity"]]
    let responses = try [
      Self.permissions([changed]), Self.permissions([Self.member()], action: nil),
    ]
    for response in responses {
      let transport = RemovalTransport([try Self.discovery(), response])
      do {
        _ = try await Self.client(transport).removeMember(
          removal, credential: Self.credential, requireCurrent: {})
        XCTFail("Changed authorization or grant reached deletion")
      } catch { XCTAssertEqual(error as? SpaceMemberRemovalError, .changed) }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "GET"])
    }
  }

  func testConfirmedDirectGroupSendsOneCanonicalBodylessDeleteThenVerifiesAbsence() async throws {
    let removal = try await Self.plan()
    let unknownSurvivor: [String: Any] = ["id": "different-grant", "link": ["type": "view"]]
    let transport = try RemovalTransport([
      Self.discovery(), Self.permissions([Self.member()]), Self.acknowledgement(),
      Self.discovery(), Self.permissions([unknownSurvivor]),
    ])
    let listing = try await Self.client(transport).removeMember(
      removal, credential: Self.credential, requireCurrent: {})
    XCTAssertTrue(listing.members.isEmpty)
    XCTAssertEqual(listing.permissionKeys, Set([Data("different-grant".utf8)]))
    let requests = await transport.requests
    let limits = await transport.limits
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "DELETE", "GET", "GET"])
    XCTAssertEqual(limits[2], 1)
    let mutation = try XCTUnwrap(requests.dropFirst(2).first)
    XCTAssertEqual(mutation.url, Self.deleteURL)
    XCTAssertNil(mutation.httpBody)
    XCTAssertNil(mutation.httpBodyStream)
    XCTAssertNil(mutation.value(forHTTPHeaderField: "Content-Type"))
    XCTAssertNoThrow(try SpaceMembersEndpoint.admit(mutation, server: Fixture.server))

    var invalid = mutation
    invalid.url = Self.permissionsURL
    XCTAssertThrowsError(try SpaceMembersEndpoint.admit(invalid, server: Fixture.server))
    invalid.url = URL(string: Self.permissionsURL.absoluteString + "/%67rant")!
    XCTAssertThrowsError(try SpaceMembersEndpoint.admit(invalid, server: Fixture.server))
    invalid.url = Self.deleteURL.appendingPathComponent("other")
    XCTAssertThrowsError(try SpaceMembersEndpoint.admit(invalid, server: Fixture.server))
    invalid = mutation
    invalid.httpBody = Data()
    XCTAssertThrowsError(try SpaceMembersEndpoint.admit(invalid, server: Fixture.server))
    invalid = mutation
    invalid.setValue("application/json", forHTTPHeaderField: "Content-Type")
    XCTAssertThrowsError(try SpaceMembersEndpoint.admit(invalid, server: Fixture.server))
  }

  func testAmbiguousAcknowledgementOrReadbackIsUncertainAndNeverRetried() async throws {
    let removal = try await Self.plan()
    let opaqueSameID: [String: Any] = ["id": "grant", "link": ["type": "view"]]
    let responses = try [
      [],
      [Self.acknowledgement(status: 200)],
      [Self.acknowledgement(body: Data("x".utf8))],
      [Self.acknowledgement(url: Self.permissionsURL)],
      [Self.acknowledgement(url: nil)],
      [Self.acknowledgement(), Self.discovery(), Self.permissions([opaqueSameID])],
      [Self.acknowledgement(), Self.discovery(), Self.permissions([["link": ["type": "view"]]])],
      [Self.acknowledgement(), Self.discovery(), Self.permissions([], url: nil)],
    ]
    for replies in responses {
      let transport = try RemovalTransport(
        [Self.discovery(), Self.permissions([Self.member()])] + replies)
      do {
        _ = try await Self.client(transport).removeMember(
          removal, credential: Self.credential, requireCurrent: {})
        XCTFail("An unverified removal reported success")
      } catch { XCTAssertEqual(error as? SpaceMemberRemovalError, .outcomeUncertain) }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.filter { $0 == "DELETE" }.count, 1)
    }
  }

  func testForeignAccountStopsBeforeAnyRequest() async throws {
    let removal = try await Self.plan()
    let transport = RemovalTransport([])
    let foreignAccount = CloudAccount(id: "different", server: Fixture.server, displayName: "Other")
    let client = SpaceMembersClient(
      account: foreignAccount, metadataTransport: transport, permissionsTransport: transport)
    do {
      _ = try await client.removeMember(removal, credential: Self.credential, requireCurrent: {})
      XCTFail("A different account attempted removal")
    } catch { XCTAssertEqual(error as? SpaceMemberRemovalError, .changed) }
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testLostScopeBeforeDispatchCancelsAndAfterDispatchBecomesUncertain() async throws {
    let removal = try await Self.plan()
    for beforeDispatch in [true, false] {
      let transport = try RemovalTransport([
        Self.discovery(), Self.permissions([Self.member()]), Self.acknowledgement(),
      ])
      let stopAt = beforeDispatch ? 5 : 6
      do {
        _ = try await Self.client(transport).removeMember(
          removal, credential: Self.credential,
          requireCurrent: { try await transport.requireCurrent(expireOn: stopAt) })
        XCTFail("Invalidated scope reported success")
      } catch {
        if beforeDispatch {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? SpaceMemberRemovalError, .outcomeUncertain)
        }
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, beforeDispatch ? ["GET", "GET"] : ["GET", "GET", "DELETE"])
    }
  }

  private static func client(_ transport: RemovalTransport) -> SpaceMembersClient {
    SpaceMembersClient(
      account: Fixture.account, metadataTransport: transport, permissionsTransport: transport)
  }

  private static func plan() async throws -> SpaceMemberRemoval {
    let transport = try RemovalTransport([discovery(), permissions([member()])])
    let listing = try await client(transport).list(in: Fixture.space, credential: credential)
    return try listing.prepareRemoval(permissionID: "grant")
  }

  private static func discovery() throws -> HTTPResponse {
    let response = try Fixture.response(["value": [Fixture.drive()]])
    return HTTPResponse(status: 200, body: response.body, url: driveURL)
  }

  private static func member(id: String = "grant") -> [String: Any] {
    var row = Fixture.member(id: id, group: true)
    row["roles"] = [viewer]
    row["inheritedFrom"] = NSNull()
    return row
  }

  private static func permissions(
    _ rows: [[String: Any]], action: String? = SpaceMemberRemovalTests.action,
    roleID: String = SpaceMemberRemovalTests.viewer,
    url: URL? = SpaceMemberRemovalTests.permissionsURL
  ) throws -> HTTPResponse {
    let response = try Fixture.response([
      "value": rows, Fixture.roleKey: [["id": roleID, "displayName": "Space Viewer"]],
      Fixture.actionKey: action.map { [$0] } ?? [],
    ])
    return HTTPResponse(status: 200, body: response.body, url: url)
  }

  private static func acknowledgement(
    status: Int = 204, body: Data = Data(), url: URL? = SpaceMemberRemovalTests.deleteURL
  ) -> HTTPResponse {
    HTTPResponse(status: status, body: body, url: url)
  }
}

extension SpaceMemberRemovalTests {
  private static func vaultFixture() throws -> (
    EncryptedSpaceMembership, HTTPResponse, HTTPResponse
  ) {
    var drive = Fixture.drive()
    drive["@libre.graph.contentType"] = "application/vnd.opencloud.vault"
    let locator = EncryptedSpaceLocator(
      accountID: Fixture.account.id, server: Fixture.server, id: Fixture.space.id,
      name: try XCTUnwrap(drive["name"] as? String), rootItemID: Fixture.space.rootItemID,
      advertisedRoot: Fixture.space.davRoot)
    let binding = EncryptedSpaceMembership(
      locator: locator, verifiedProof: Data(EncryptedSpaceFixtures.token.utf8), session: UUID())
    let discovery = try Fixture.response(["value": [drive]])
    let xml = EncryptedSpaceFixtures.xml(href: Fixture.space.davRoot.absoluteString)
    return (
      binding, HTTPResponse(status: 200, body: discovery.body, url: driveURL),
      HTTPResponse(status: 207, body: Data(xml.utf8), url: Fixture.space.davRoot)
    )
  }

  func testEncryptedMembersRequireBoundProjectMarkerAndExactProofBeforeChangingGrant() async throws
  {
    let (vault, drive, root) = try Self.vaultFixture()
    for scenario in ["allowed", "differentProof", "ordinary", "changedAfterReview"] {
      let badRoot = HTTPResponse(
        status: 207,
        body: Data(
          EncryptedSpaceFixtures.xml(
            href: Fixture.space.davRoot.absoluteString,
            id: scenario == "differentProof" ? "root" : "replacement",
            proof: String(EncryptedSpaceFixtures.token.dropLast()) + "A"
          ).utf8), url: Fixture.space.davRoot)
      let grant = try Self.permissions([Self.member()])
      let transport = try RemovalTransport([
        scenario == "ordinary" ? Self.discovery() : drive,
        scenario == "differentProof" ? badRoot : root, grant,
        drive, root, grant, scenario == "changedAfterReview" ? badRoot : root,
        Self.acknowledgement(), drive, root, Self.permissions([]),
      ])
      let client = SpaceMembersClient(
        account: Fixture.account, metadataTransport: transport, permissionsTransport: transport,
        vault: vault)
      do {
        let listing = try await client.list(in: vault.space, credential: Self.credential)
        let removal = try listing.prepareRemoval(permissionID: "grant")
        let after = try await client.removeMember(
          removal, credential: Self.credential, requireCurrent: {})
        XCTAssertTrue(after.members.isEmpty)
        XCTAssertEqual(scenario, "allowed")
      } catch {
        XCTAssertNotEqual(scenario, "allowed", String(describing: error))
      }
      let sent = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(sent.filter { $0 == "DELETE" }.count, scenario == "allowed" ? 1 : 0)
      if scenario == "ordinary" { XCTAssertEqual(sent, ["GET"]) }
      if scenario == "differentProof" { XCTAssertEqual(sent, ["GET", "PROPFIND"]) }
      if scenario == "changedAfterReview" { XCTAssertEqual(sent.last, "PROPFIND") }
    }
  }
}
