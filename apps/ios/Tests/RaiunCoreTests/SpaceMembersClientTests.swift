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

extension SpaceMembersClientTests {
  func testRoleUpdateUsesOnlyTheProjectRootRouteAndReturnsFreshReadback() async throws {
    for group in [false, true] {
      let change = try await Self.roleChange(group: group)
      let previous = try Self.memberList([Self.roleMember(group: group)])
      let updated = Self.roleMember(role: Self.editor, group: group)
      let transport = SpaceMembersRecordingTransport([
        try Self.project(), previous, try Self.acknowledgement(updated),
        try Self.project(), try Self.memberList([updated]),
      ])
      let result = try await Self.client(transport).updateRole(
        change, credential: .bearer("synthetic-token"), requireCurrent: {})
      XCTAssertEqual(result.members.first?.roles, [Self.editor])
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PATCH", "GET", "GET"])
      let patch = requests[2]
      XCTAssertEqual(patch.url?.absoluteString, Self.updateURL.absoluteString)
      XCTAssertEqual(patch.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
      XCTAssertEqual(patch.value(forHTTPHeaderField: "Content-Type"), "application/json")
      XCTAssertFalse(patch.httpShouldHandleCookies)
      XCTAssertNil(patch.httpBodyStream)
      let payload = try JSONSerialization.jsonObject(with: XCTUnwrap(patch.httpBody))
      XCTAssertEqual(payload as? [String: [String]], ["roles": [Self.editor]])
      XCTAssertNoThrow(try SpaceMembersEndpoint.admit(patch, server: SpaceMembersFixtures.server))

      for body in [
        "{\"roles\":[\"one\",\"two\"]}", "{\"roles\":[\"one\"],\"grantedToV2\":{}}",
        "{\"roles\":[\"first\"],\"roles\":[\"second\"]}", "{\"roles\":[]}",
        "{\"roles\":[\"63e64e19-8d43-42ec-a738-2b6af2610efa\"]}",
      ] {
        var invalid = patch
        invalid.httpBody = Data(body.utf8)
        XCTAssertThrowsError(
          try SpaceMembersEndpoint.admit(invalid, server: SpaceMembersFixtures.server))
      }
    }
  }

  func testCannotPrepareAChangeWithoutDirectOrdinaryIdentityActionAndBothRoles() async throws {
    var legacy = Self.roleMember()
    legacy["grantedToV2"] = ["user": ["id": "identity"]]
    var inherited = Self.roleMember()
    inherited["inheritedFrom"] = ["id": "ancestor"]
    var aggregate = Self.roleMember()
    aggregate["grantedToIdentitiesV2"] = [["id": "other"]]
    var custom = Self.roleMember()
    custom["roles"] = ["custom-role"]
    var multiRole = Self.roleMember()
    multiRole["roles"] = [SpaceMembersFixtures.viewer, Self.editor]
    let barred = [
      try Self.memberList(
        [Self.roleMember()], actions: ["libre.graph/driveItem/permissions/create"]),
      try Self.memberList([Self.roleMember()], actions: nil),
      try Self.memberList([Self.roleMember()], allowEditor: false),
      try Self.memberList([legacy]), try Self.memberList([inherited]),
      try Self.memberList([aggregate]), try Self.memberList([custom]),
      try Self.memberList([multiRole]), try Self.memberList([]),
    ]
    for response in barred {
      let transport = SpaceMembersRecordingTransport([try Self.project(), response])
      let listing = try await Self.client(transport).list(
        in: SpaceMembersFixtures.space, credential: .bearer("synthetic-token"))
      XCTAssertThrowsError(
        try listing.prepareRoleChange(permissionID: "grant:member", roleID: Self.editor))
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    }
  }

  func testChangedProjectPermissionAndRecipientStopBeforePatch() async throws {
    let change = try await Self.roleChange()
    let stale = [
      [try Self.project(type: "personal")],
      [try Self.project(), try Self.memberList([])],
      [try Self.project(), try Self.memberList([Self.roleMember(identity: "replacement")])],
      [try Self.project(), try Self.memberList([Self.roleMember(group: true)])],
      [try Self.project(), try Self.memberList([Self.roleMember(role: Self.editor)])],
      [try Self.project(), try Self.memberList([Self.roleMember()], actions: nil)],
      [try Self.project(), try Self.memberList([Self.roleMember()], allowEditor: false)],
    ]
    for replies in stale {
      let transport = SpaceMembersRecordingTransport(replies)
      do {
        _ = try await Self.client(transport).updateRole(
          change, credential: .bearer("synthetic-token"), requireCurrent: {})
        XCTFail("A changed project, grant or role reached dispatch")
      } catch {
        XCTAssertNotEqual(error as? SpaceMemberRoleChangeError, .outcomeUncertain)
      }
      let (requests, _) = await transport.recorded()
      XCTAssertFalse(requests.contains { $0.httpMethod == "PATCH" })
    }
  }

  func testWrongAccountOrServerDoesNotSendAnyRequest() async throws {
    let change = try await Self.roleChange()
    let fixture = SpaceMembersFixtures.self
    for account in [
      CloudAccount(id: "other", server: fixture.server, displayName: "Other"),
      CloudAccount(
        id: fixture.account.id, server: URL(string: "https://MEMBERS.example.test/install")!,
        displayName: "Server alias"),
    ] {
      let transport = SpaceMembersRecordingTransport([])
      let client = SpaceMembersClient(
        account: account, metadataTransport: transport, permissionsTransport: transport)
      do {
        _ = try await client.updateRole(
          change, credential: .bearer("synthetic-token"), requireCurrent: {})
        XCTFail("A foreign account or server reused a confirmed change")
      } catch { XCTAssertEqual(error as? SpaceMemberRoleChangeError, .changed) }
      let (requests, _) = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testAmbiguousAcknowledgementOrReadbackIsNeverRetried() async throws {
    let change = try await Self.roleChange()
    let valid = Self.roleMember(role: Self.editor)
    let paths = [
      [HTTPResponse(status: 204, body: Data(), url: Self.updateURL)],
      [HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: valid))],
      [try Self.acknowledgement(Self.roleMember(role: Self.editor, identity: "other"))],
      [try Self.acknowledgement(Self.roleMember())],
      [try Self.acknowledgement(valid), try Self.project(), try Self.memberList([])],
      [
        try Self.acknowledgement(valid), try Self.project(),
        try Self.memberList([Self.roleMember()]),
      ],
    ]
    for replies in paths {
      let transport = SpaceMembersRecordingTransport(
        [try Self.project(), try Self.memberList([Self.roleMember()])] + replies)
      do {
        _ = try await Self.client(transport).updateRole(
          change, credential: .bearer("synthetic-token"), requireCurrent: {})
        XCTFail("An ambiguous server response produced a confirmed update")
      } catch { XCTAssertEqual(error as? SpaceMemberRoleChangeError, .outcomeUncertain) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 1)
    }
  }

  func testSceneWithdrawalBeforeAndAfterPatchStopsPublication() async throws {
    let change = try await Self.roleChange()
    for stopAt in [5, 6] {
      let transport = SpaceMembersRecordingTransport([
        try Self.project(), try Self.memberList([Self.roleMember()]),
        try Self.acknowledgement(Self.roleMember(role: Self.editor)),
      ])
      let gate = SpaceMemberAdmissionGate(stopAt: stopAt)
      do {
        _ = try await Self.client(transport).updateRole(
          change, credential: .bearer("synthetic-token"), requireCurrent: { try await gate.check() }
        )
        XCTFail("Admission loss published a result")
      } catch {
        if stopAt == 5 {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? SpaceMemberRoleChangeError, .outcomeUncertain)
        }
      }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(
        requests.map(\.httpMethod), stopAt == 5 ? ["GET", "GET"] : ["GET", "GET", "PATCH"])
    }
  }

  private static let editor = "2d3a4544-0e5d-4126-9e4c-895cc4054358"
  private static let updateURL = URL(
    string:
      "https://members.example.test/install/graph/v1beta1/drives/space%21root/root/permissions/grant%3Amember"
  )!

  private static func roleChange(group: Bool = false) async throws -> SpaceMemberRoleChange {
    let transport = SpaceMembersRecordingTransport([
      try project(), try memberList([roleMember(group: group)]),
    ])
    let listing = try await client(transport).list(
      in: SpaceMembersFixtures.space, credential: .bearer("synthetic-token"))
    return try listing.prepareRoleChange(permissionID: "grant:member", roleID: editor)
  }

  private static func project(type: String = "project") throws -> HTTPResponse {
    try SpaceMembersFixtures.response(["value": [SpaceMembersFixtures.drive(type: type)]])
  }

  private static func roleMember(
    role: String = SpaceMembersFixtures.viewer, group: Bool = false, identity: String = "identity"
  ) -> [String: Any] {
    let recipient =
      group
      ? ["group": ["id": identity, "displayName": "Team"]]
      : ["user": ["id": identity, "displayName": "Alice", "@libre.graph.userType": "Member"]]
    return ["id": "grant:member", "roles": [role], "grantedToV2": recipient]
  }

  private static func memberList(
    _ members: [[String: Any]], actions: [String]? = ["libre.graph/driveItem/permissions/update"],
    allowEditor: Bool = true
  ) throws -> HTTPResponse {
    var roles = [["id": SpaceMembersFixtures.viewer, "displayName": "Viewer"]]
    if allowEditor { roles.append(["id": editor, "displayName": "Editor"]) }
    var object: [String: Any] = ["value": members, SpaceMembersFixtures.roleKey: roles]
    object[SpaceMembersFixtures.actionKey] = actions
    return try SpaceMembersFixtures.response(object)
  }

  private static func acknowledgement(_ row: [String: Any]) throws -> HTTPResponse {
    HTTPResponse(
      status: 200, body: try JSONSerialization.data(withJSONObject: row), url: updateURL)
  }
}

extension SpaceMembersClientTests {
  func testInviteOnlyOneCanonicalRecipientAndReadBackTheExactNewGrant() async throws {
    for group in [false, true] {
      let invitation = try await Self.invitation(group: group)
      let created = Self.roleMember(role: Self.editor, group: group)
      let transport = SpaceMembersRecordingTransport([
        try Self.project(), try Self.inviteList([]), try Self.directoryReply(group: group),
        try Self.inviteReceipt([created]), try Self.project(), try Self.inviteList([created]),
      ])
      let result = try await Self.client(transport).inviteMember(
        invitation, credential: .bearer("synthetic-token"), directory: Self.directory(transport),
        requireCurrent: {})
      XCTAssertEqual(result.members.map(\.id), ["grant:member"])
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "GET", "POST", "GET", "GET"])
      let request = requests[3]
      XCTAssertEqual(request.url?.absoluteString, Self.inviteURL.absoluteString)
      let body = try XCTUnwrap(request.httpBody)
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
      XCTAssertEqual(Set(payload.keys), ["roles", "recipients"])
      XCTAssertEqual(payload["roles"] as? [String], [Self.editor])
      XCTAssertEqual(
        payload["recipients"] as? [[String: String]],
        [["objectId": "identity", "@libre.graph.recipient.type": group ? "group" : "user"]])
      XCTAssertNoThrow(try SpaceMembersEndpoint.admit(request, server: SpaceMembersFixtures.server))

      let bodyString = try XCTUnwrap(String(data: body, encoding: .utf8))
      for invalid in [
        bodyString.replacingOccurrences(
          of: "\"objectId\":", with: "\"sendInvitation\":true,\"objectId\":"),
        bodyString.replacingOccurrences(of: group ? "\"group\"" : "\"user\"", with: "\"guest\""),
      ] {
        var unapproved = request
        unapproved.httpBody = Data(invalid.utf8)
        XCTAssertThrowsError(
          try SpaceMembersEndpoint.admit(unapproved, server: SpaceMembersFixtures.server))
      }
    }
  }

  func testInviteStopsOnExistingOpaqueGrantUnusableCollectionOrChangedRecipient() async throws {
    let invitation = try await Self.invitation()
    let hiddenGuest: [String: Any] = [
      "id": "other-grant", "roles": [SpaceMembersFixtures.viewer],
      "grantedToV2": ["user": ["id": "identity", "@libre.graph.userType": "Guest"]],
    ]
    let ambiguous: [String: Any] = ["id": "opaque-grant", "invitation": ["email": "fixture"]]
    let ambiguousRoles = try SpaceMembersFixtures.response([
      "value": [], SpaceMembersFixtures.actionKey: ["libre.graph/driveItem/permissions/create"],
      SpaceMembersFixtures.roleKey: [
        ["id": Self.editor, "displayName": "Editor"],
        ["id": "other-role", "displayName": "Éditor"],
      ],
    ])
    let cases: [(responses: [HTTPResponse], error: SpaceMemberInvitationError, gets: Int)] = [
      ([try Self.inviteList([hiddenGuest])], .alreadyGranted, 2),
      ([try Self.inviteList([ambiguous])], .unavailable, 2),
      ([try Self.memberList([])], .unavailable, 2),
      ([ambiguousRoles], .unavailable, 2),
      ([try Self.inviteList([]), try Self.directoryReply(name: "Renamed")], .changed, 3),
      ([try Self.inviteList([]), try Self.directoryReply(ambiguousName: true)], .changed, 3),
    ]
    for test in cases {
      let transport = SpaceMembersRecordingTransport([try Self.project()] + test.responses)
      do {
        _ = try await Self.client(transport).inviteMember(
          invitation, credential: .bearer("synthetic-token"), directory: Self.directory(transport),
          requireCurrent: {})
        XCTFail("Ineligible invitation reached a confirmed result")
      } catch { XCTAssertEqual(error as? SpaceMemberInvitationError, test.error) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), Array(repeating: "GET", count: test.gets))
    }
  }

  func testUncertainInviteDoesNotRetryOrAcceptAnUnverifiedGrant() async throws {
    let invitation = try await Self.invitation()
    let created = Self.roleMember(role: Self.editor)
    var differentGrant = created
    differentGrant["id"] = "different-grant"
    let replies: [[HTTPResponse]] = [
      [HTTPResponse(status: 409, body: Data(), url: Self.inviteURL)],
      [try Self.inviteReceipt([created, differentGrant])],
      [try Self.inviteReceipt([Self.roleMember(role: Self.editor, identity: "foreign")])],
      [
        try Self.inviteReceipt([created]), try Self.project(),
        try Self.inviteList([differentGrant]),
      ],
      [
        try Self.inviteReceipt([created]), try Self.project(),
        try Self.inviteList([created, differentGrant]),
      ],
    ]
    for reply in replies {
      let transport = SpaceMembersRecordingTransport(
        [
          try Self.project(), try Self.inviteList([]), try Self.directoryReply(),
        ] + reply)
      do {
        _ = try await Self.client(transport).inviteMember(
          invitation, credential: .bearer("synthetic-token"), directory: Self.directory(transport),
          requireCurrent: {})
        XCTFail("An uncertain invite was published")
      } catch { XCTAssertEqual(error as? SpaceMemberInvitationError, .outcomeUncertain) }
      let (requests, _) = await transport.recorded()
      XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    }
  }

  private static let inviteURL = URL(
    string: "https://members.example.test/install/graph/v1beta1/drives/space%21root/root/invite")!

  private static func invitation(group: Bool = false) async throws -> SpaceMemberInvitation {
    let transport = SpaceMembersRecordingTransport([
      try project(), try inviteList([]), try directoryReply(group: group),
    ])
    let credential = AccessCredential.bearer("synthetic-token")
    let listing = try await client(transport).list(
      in: SpaceMembersFixtures.space, credential: credential)
    let recipients = try await directory(transport).search(
      query: "Identity", kind: group ? .group : .user, in: listing, credential: credential,
      requireCurrent: {})
    return try listing.prepareInvitation(recipient: XCTUnwrap(recipients.first), roleID: editor)
  }

  private static func directory(
    _ transport: SpaceMembersRecordingTransport
  ) -> SpaceMemberInviteDirectoryClient {
    .init(account: SpaceMembersFixtures.account, transport: transport)
  }

  private static func directoryReply(
    group: Bool = false, name: String = "Identity", ambiguousName: Bool = false
  ) throws -> HTTPResponse {
    let server = SpaceMembersFixtures.server
    let path = group ? "graph/v1.0/groups" : "graph/v1.0/users"
    var parts = try XCTUnwrap(
      URLComponents(url: server.appendingPathComponent(path), resolvingAgainstBaseURL: false))
    parts.queryItems = [URLQueryItem(name: "$search", value: "\"Identity\"")]
    var row = ["id": "identity", "displayName": name]
    if !group { row["userType"] = "Member" }
    var rows = [row]
    if ambiguousName {
      row["id"] = "different-identity"
      row["displayName"] = "  Ídentity  "
      rows.append(row)
    }
    return HTTPResponse(
      status: 200, body: try JSONSerialization.data(withJSONObject: ["value": rows]),
      url: try XCTUnwrap(parts.url))
  }

  private static func inviteList(_ rows: [[String: Any]]) throws -> HTTPResponse {
    try memberList(rows, actions: ["libre.graph/driveItem/permissions/create"])
  }

  private static func inviteReceipt(_ rows: [[String: Any]]) throws -> HTTPResponse {
    HTTPResponse(
      status: 200, body: try JSONSerialization.data(withJSONObject: ["value": rows]), url: inviteURL
    )
  }
}

private actor SpaceMemberAdmissionGate {
  private var checks = 0
  private let stopAt: Int

  init(stopAt: Int) { self.stopAt = stopAt }

  func check() throws {
    checks += 1
    if checks >= stopAt { throw CancellationError() }
  }
}
