import Foundation
import XCTest

@testable import RaiunCore

final class GuestPermissionsParserTests: XCTestCase {
  func testServerNineEmptyFileAndFolderWireFixturesRequireRolesButNotValue() throws {
    for (body, count) in [
      (GuestPermissionsFixtures.emptyFile, 2), (GuestPermissionsFixtures.emptyFolder, 3),
    ] {
      let result = try GuestPermissionsParser.parse(
        HTTPResponse(status: 200, body: Data(body.utf8)))
      XCTAssertTrue(result.guests.isEmpty)
      XCTAssertEqual(result.roles.count, count)
      XCTAssertEqual(result.roles.first?.id, GuestPermissionsFixtures.viewer)
      XCTAssertEqual(result.roles.first?.name, "Can view")
    }
  }

  func testOnlyExactGuestIdentitySurvivesMixedPermissionInventory() throws {
    let fixture = GuestPermissionsFixtures.self
    let ignored: [[String: Any]] = [
      [
        "id": "member",
        "grantedToV2": ["user": ["id": "member@example.test", "@libre.graph.userType": "Member"]],
      ],
      ["id": "group", "grantedToV2": ["group": ["id": "group"]]],
      ["id": "federated", "grantedToV2": ["user": ["@libre.graph.userType": "Federated"]]],
      ["id": "wrong-case", "grantedToV2": ["user": ["@libre.graph.userType": "guest"]]],
      ["id": "untyped", "grantedToV2": ["user": ["userType": "Guest"]]],
      fixture.guest(extra: ["link": ["webUrl": "https://secret.invalid/private-token"]]),
      ["id": "unknown", "customSecret": "private-token"],
    ]
    let result = try GuestPermissionsParser.parse(
      fixture.response(rows: [fixture.guest()] + ignored))
    XCTAssertEqual(result.guests.count, 1)
    XCTAssertEqual(result.guests.first?.email, "guest@example.test")
    XCTAssertEqual(result.guests.first?.roles, [fixture.viewer])
    XCTAssertEqual(result.guests.first?.expirationDateTime, "2027-02-01T12:00:00Z")
    XCTAssertFalse(String(describing: result).contains("private-token"))
  }

  func testMissingValueNeverRelaxesMalformedRoleOrCollectionMetadata() throws {
    let fixture = GuestPermissionsFixtures.self
    let invalid: [[String: Any]] = [
      [:], [fixture.roleKey: NSNull()], [fixture.roleKey: [:]],
      [fixture.roleKey: [["id": "unknown", "displayName": "Viewer"]]],
      [fixture.roleKey: [["id": fixture.viewer, "displayName": "\n"]]],
      [fixture.roleKey: fixture.roles + fixture.roles],
      [fixture.roleKey: fixture.roles, "value": NSNull()],
      [fixture.roleKey: fixture.roles, "value": [:]],
      [fixture.roleKey: fixture.roles, "value": [1]],
      [fixture.roleKey: fixture.roles, "@odata.nextLink": NSNull()],
      [fixture.roleKey: fixture.roles, "@odata.nextLink": "https://secret.invalid/token"],
      [fixture.roleKey: fixture.roles, "@odata.deltaLink": "opaque"],
    ]
    for root in invalid {
      XCTAssertThrowsError(try GuestPermissionsParser.parse(fixture.json(root))) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
        XCTAssertFalse(String(describing: $0).contains("secret.invalid"))
      }
    }
  }

  func testMalformedRecognizedGuestCannotBecomeSuccessfulEmptyInventory() throws {
    let fixture = GuestPermissionsFixtures.self
    let rows = [
      fixture.guest(extra: ["id": ".."]), fixture.guest(extra: ["id": NSNull()]),
      fixture.guest(email: "name <guest@example.test>"), fixture.guest(email: "a\n@example.test"),
      fixture.guest(extra: ["roles": ["unknown"]]), fixture.guest(extra: ["roles": []]),
      fixture.guest(extra: ["roles": [fixture.viewer, fixture.viewer]]),
      fixture.guest(extra: ["roles": [true]]),
      fixture.guest(extra: ["expirationDateTime": "tomorrow"]),
      fixture.guest(extra: ["expirationDateTime": "2027-02-29T12:00:00Z"]),
      fixture.guest(extra: ["expirationDateTime": "2027-02-01T25:00:00Z"]),
      fixture.guest(extra: ["expirationDateTime": true]),
    ]
    for row in rows {
      XCTAssertThrowsError(try GuestPermissionsParser.parse(fixture.response(rows: [row]))) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    XCTAssertThrowsError(
      try GuestPermissionsParser.parse(fixture.response(rows: [fixture.guest(), fixture.guest()])))
  }

  func testOpaquePermissionKeysPreserveDistinctUnicodeBytesAndOptionalExpiry() throws {
    let fixture = GuestPermissionsFixtures.self
    let result = try GuestPermissionsParser.parse(
      fixture.response(rows: [
        fixture.guest(extra: ["id": "\u{00e9}", "expirationDateTime": NSNull()]),
        fixture.guest(extra: ["id": "e\u{0301}", "expirationDateTime": "2027-02-01T12:00:00.123Z"]),
      ]))
    XCTAssertEqual(result.guests.count, 2)
    XCTAssertNotEqual(result.guests[0].key, result.guests[1].key)
    XCTAssertNil(result.guests[0].expirationDateTime)
  }

  func testBoundsHTTPAndPartialMetadataCannotBypassParser() throws {
    let fixture = GuestPermissionsFixtures.self
    let oversized = HTTPResponse(
      status: 200, body: Data(repeating: 32, count: GuestPermissionsParser.maximumBytes + 1))
    XCTAssertThrowsError(try GuestPermissionsParser.parse(oversized)) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
    for status in [302, 401, 403, 404, 429, 500] {
      XCTAssertThrowsError(
        try GuestPermissionsParser.parse(
          HTTPResponse(status: status, body: Data("private-token".utf8)))
      ) {
        XCTAssertEqual($0 as? CloudError, .http(status))
        XCTAssertFalse(String(describing: $0).contains("private-token"))
      }
    }
    let valid = fixture.response()
    XCTAssertThrowsError(
      try GuestPermissionsParser.parse(
        HTTPResponse(status: 200, body: valid.body, contentRange: "bytes 0-1/2")))
    let manyGuests = (0..<1_001).map { fixture.guest(extra: ["id": "guest-\($0)"]) }
    XCTAssertThrowsError(try GuestPermissionsParser.parse(fixture.response(rows: manyGuests)))
    let manyRoles = (0..<65).map { index in
      [
        "id": String(format: "00000000-0000-0000-0000-%012d", index),
        "displayName": "Role \(index)",
      ]
    }
    XCTAssertThrowsError(
      try GuestPermissionsParser.parse(fixture.json([fixture.roleKey: manyRoles])))
    let nested = String(repeating: "[", count: 33) + "0" + String(repeating: "]", count: 33)
    let role = "{\"id\":\"\(fixture.viewer)\",\"displayName\":\"Can view\"}"
    let deepRoot = "{\"\(fixture.roleKey)\":[\(role)],\"ignored\":\(nested)}"
    XCTAssertThrowsError(
      try GuestPermissionsParser.parse(HTTPResponse(status: 200, body: Data(deepRoot.utf8))))
    let manyContainers = fixture.json([
      fixture.roleKey: fixture.roles, "ignored": Array(repeating: [Int](), count: 20_001),
    ])
    XCTAssertThrowsError(try GuestPermissionsParser.parse(manyContainers))
  }

  func testAssignedRoleOutsideCallerAssignableRolesRemainsVisibleWithoutNewAuthority() throws {
    let fixture = GuestPermissionsFixtures.self
    // The caller-filtered roster describes assignable roles. Existing grants are independent.
    let existingRole = "fb6c3e19-e378-47e5-b277-9732f9de6e21"
    let result = try GuestPermissionsParser.parse(
      fixture.response(rows: [
        fixture.guest(), fixture.guest(extra: ["id": "other-guest", "roles": [existingRole]]),
      ]))
    XCTAssertEqual(result.roles.map(\.id), [fixture.viewer])
    XCTAssertEqual(result.guests.map(\.roles), [[fixture.viewer], [existingRole]])
  }
}

enum GuestPermissionsFixtures {
  static let viewer = "b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"
  static let roleKey = "@libre.graph.permissions.roles.allowedValues"
  static var roles: [[String: Any]] { [["id": viewer, "displayName": "Can view"]] }

  static func json(_ root: [String: Any]) -> HTTPResponse {
    HTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: root))
  }
  static func response(rows: [[String: Any]] = []) -> HTTPResponse {
    json([roleKey: roles, "value": rows])
  }
  static func guest(email: String = "guest@example.test", extra: [String: Any] = [:]) -> [String:
    Any]
  {
    var row: [String: Any] = [
      "id": "guest-permission", "roles": [viewer], "expirationDateTime": "2027-02-01T12:00:00Z",
      "grantedToV2": ["user": ["id": email, "@libre.graph.userType": "Guest"]],
    ]
    row.merge(extra) { _, new in new }
    return row
  }
}
