import Foundation
import XCTest

@testable import RaiunCore

enum SpaceMembersFixtures {
  static let roleKey = "@libre.graph.permissions.roles.allowedValues"
  static let actionKey = "@libre.graph.permissions.actions.allowedValues"
  static let viewer = "b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"
  static let server = URL(string: "https://members.example.test/install")!
  static let account = CloudAccount(id: "account", server: server, displayName: "Synthetic")
  static let space = CloudSpace(
    id: "space!root", name: "Captured",
    davRoot: server.appendingPathComponent("dav/spaces/project"),
    rootItemID: "root")

  static func response(_ object: [String: Any]) throws -> HTTPResponse {
    HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: object))
  }

  static func permissions(_ rows: [[String: Any]] = []) throws -> HTTPResponse {
    try response([
      "value": rows, roleKey: [["id": viewer, "displayName": "Viewer"]],
      actionKey: ["libre.graph/driveItem/permissions/read"],
    ])
  }

  static func member(id: String = "grant", group: Bool = false) -> [String: Any] {
    [
      "id": id, "roles": [viewer],
      "grantedToV2": [group ? "group" : "user": ["id": "identity", "displayName": "Team / Alice"]],
    ]
  }

  static func drive(type: Any = "project", id: String = "space!root") -> [String: Any] {
    [
      "id": id, "driveType": type, "name": "Fresh project",
      "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
    ]
  }
}

final class SpaceMembersParserTests: XCTestCase {
  func testRealUsersGroupsAndExistingRolesAreIndependentOfAssignableRoles() throws {
    var user = SpaceMembersFixtures.member()
    user["roles"] = ["existing-manager-role"]
    let result = try SpaceMembersParser.permissions(
      SpaceMembersFixtures.permissions([
        user, SpaceMembersFixtures.member(id: "group", group: true),
      ]))
    XCTAssertEqual(result.members.count, 2)
    XCTAssertEqual(result.members[0].kind, .user)
    XCTAssertEqual(result.members[1].kind, .group)
    XCTAssertEqual(result.members[0].identityID, "identity")
    XCTAssertEqual(result.members[0].roles, ["existing-manager-role"])
    XCTAssertEqual(result.roles?.first?.id, SpaceMembersFixtures.viewer)
    XCTAssertEqual(result.actions, ["libre.graph/driveItem/permissions/read"])
  }

  func testGuestFederatedLinkAndNoRecipientNeverBecomeOrdinaryMembers() throws {
    let rows: [[String: Any]] = [
      ["grantedToV2": ["user": ["@libre.graph.userType": "Guest", "id": "guest@example.test"]]],
      ["grantedToV2": ["user": ["@libre.graph.userType": "Federated", "id": "remote"]]],
      ["grantedToV2": ["user": ["@libre.graph.userType": "guest", "id": "unknown"]]],
      ["link": ["webUrl": "https://private.invalid/token"]], ["id": "no-recipient"],
      ["grantedTo": ["user": ["id": "legacy-recipient"]]],
    ]
    let result = try SpaceMembersParser.permissions(SpaceMembersFixtures.permissions(rows))
    XCTAssertTrue(result.members.isEmpty)
    XCTAssertFalse(String(describing: result).contains("private.invalid"))
  }

  func testExplicitMemberAndNameFallbackPreserveLiteralIdentity() throws {
    let row: [String: Any] = [
      "id": "grant", "roles": [SpaceMembersFixtures.viewer],
      "grantedToV2": ["user": ["id": "<literal-user>", "@libre.graph.userType": "Member"]],
    ]
    let result = try SpaceMembersParser.permissions(SpaceMembersFixtures.permissions([row]))
    XCTAssertEqual(result.members.first?.name, "<literal-user>")
  }

  func testOmittedEmptyValueRequiresRecognizedMetadataAndKeepsUnknownDistinctFromEmpty() throws {
    let rolesOnly = try SpaceMembersParser.permissions(
      SpaceMembersFixtures.response([SpaceMembersFixtures.roleKey: []]))
    XCTAssertTrue(rolesOnly.members.isEmpty)
    XCTAssertNotNil(rolesOnly.roles)
    XCTAssertNil(rolesOnly.actions)
    let actionsOnly = try SpaceMembersParser.permissions(
      SpaceMembersFixtures.response([SpaceMembersFixtures.actionKey: []]))
    XCTAssertNil(actionsOnly.roles)
    XCTAssertEqual(actionsOnly.actions, [])
    XCTAssertThrowsError(try SpaceMembersParser.permissions(SpaceMembersFixtures.response([:])))
  }

  func testMalformedCollectionsAnnotationsAndPaginationAreRejected() throws {
    let objects: [[String: Any]] = [
      ["value": NSNull()], ["value": [:]], ["value": [false]],
      [SpaceMembersFixtures.roleKey: NSNull()], [SpaceMembersFixtures.actionKey: [true]],
      [SpaceMembersFixtures.roleKey: [["id": "role"]]],
      [SpaceMembersFixtures.roleKey: [], "@odata.nextLink": NSNull()],
      [SpaceMembersFixtures.roleKey: [], "@odata.deltaLink": "opaque"],
    ]
    for object in objects {
      XCTAssertThrowsError(
        try SpaceMembersParser.permissions(SpaceMembersFixtures.response(object)))
    }
  }

  func testMalformedRecognizedIdentityCannotBecomeAnEmptySuccess() throws {
    let rows: [[String: Any]] = [
      ["grantedToV2": NSNull()], ["grantedToV2": ["user": false]],
      ["grantedToV2": ["user": [:], "group": [:]]],
      ["id": "grant", "roles": [], "grantedToV2": ["user": ["id": "user"]]],
      ["id": "grant", "roles": [true], "grantedToV2": ["group": ["id": "group"]]],
      ["id": "grant", "roles": ["role", "role"], "grantedToV2": ["user": ["id": "user"]]],
      ["id": "grant", "roles": ["role"], "grantedToV2": ["user": ["id": "\n"]]],
      [
        "id": "grant", "roles": ["role"],
        "grantedToV2": ["user": ["id": "u", "displayName": false]],
      ],
    ]
    for row in rows {
      XCTAssertThrowsError(
        try SpaceMembersParser.permissions(SpaceMembersFixtures.permissions([row])))
    }
  }

  func testByteDistinctPermissionKeysDoNotCollapseAndExactDuplicatesAreRejected() throws {
    let rows = [
      SpaceMembersFixtures.member(id: "\u{00e9}"),
      SpaceMembersFixtures.member(id: "e\u{0301}"),
    ]
    let result = try SpaceMembersParser.permissions(SpaceMembersFixtures.permissions(rows))
    XCTAssertEqual(result.members.count, 2)
    XCTAssertNotEqual(result.members[0].key, result.members[1].key)
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(SpaceMembersFixtures.permissions([rows[0], rows[0]])))
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(
        SpaceMembersFixtures.response([SpaceMembersFixtures.actionKey: ["read", "read"]])))
    let role = ["id": "role", "displayName": "Viewer"]
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(
        SpaceMembersFixtures.response([SpaceMembersFixtures.roleKey: [role, role]])))
  }

  func testByteCountDepthAndTextBoundsApplyBeforePublishing() throws {
    let fixtures = SpaceMembersFixtures.self
    let oversized = Data(repeating: 32, count: SpaceMembersParser.maximumBytes + 1)
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(
        HTTPResponse(status: 200, body: oversized)))
    let nested = String(repeating: "[", count: 33) + "0" + String(repeating: "]", count: 33)
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(HTTPResponse(status: 200, body: Data(nested.utf8))))
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(
        fixtures.permissions(Array(repeating: fixtures.member(), count: 1_001))))
    var long = fixtures.member()
    long["id"] = String(repeating: "x", count: 4_097)
    XCTAssertThrowsError(try SpaceMembersParser.permissions(fixtures.permissions([long])))
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(
        fixtures.response([fixtures.actionKey: Array(repeating: "a", count: 257)])))
    let roles = (0..<65).map { ["id": "role-\($0)", "displayName": "Viewer"] }
    XCTAssertThrowsError(
      try SpaceMembersParser.permissions(fixtures.response([fixtures.roleKey: roles])))
  }

  func testHTTPPartialAndMalformedJSONRemainFailures() throws {
    for response in [
      HTTPResponse(status: 204, body: Data()), HTTPResponse(status: 403, body: Data()),
      HTTPResponse(status: 200, body: Data("{}".utf8), contentRange: "bytes 0-1/2"),
      HTTPResponse(status: 200, body: Data("{".utf8)),
    ] { XCTAssertThrowsError(try SpaceMembersParser.permissions(response)) }
  }
}
