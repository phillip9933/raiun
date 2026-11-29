import Foundation
import XCTest

@testable import RaiunCore

final class ItemSharingParserTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self

  func testRangedShareListsCannotConfirmAnEmptyOrCompleteInventory() throws {
    for values in [[], [fixture.share()]] as [[[String: Any]]] {
      let complete = fixture.ocs(values)
      XCTAssertEqual(
        try ItemSharingParser.rows(complete, resourceID: "target").count, values.count)
      for range in ["items 0-0/2", "bytes 0-255/512", "items */0", ""] {
        let ranged = HTTPResponse(status: 200, body: complete.body, contentRange: range)
        XCTAssertThrowsError(try ItemSharingParser.rows(ranged, resourceID: "target")) {
          XCTAssertEqual($0 as? CloudError, .invalidResponse)
        }
      }
    }
  }

  func testRangedCapabilitiesCannotEnableSharingOrChangePublicLinkRequirements() throws {
    let complete = fixture.capability([
      "api_enabled": true,
      "public": ["enabled": true, "password": ["enforced": true]],
    ])
    let accepted = try ItemSharingParser.capabilities(complete)
    XCTAssertTrue(accepted.sharingEnabled)
    XCTAssertTrue(accepted.publicLinkPasswordEnforced)
    for range in ["items 0-0/2", "bytes 0-255/512", ""] {
      let ranged = HTTPResponse(status: 200, body: complete.body, contentRange: range)
      XCTAssertThrowsError(try ItemSharingParser.capabilities(ranged)) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
  }

  func testExactCapabilitiesAndLinkPolicyDoNotUseProductVersion() throws {
    let response = fixture.ocs([
      "version": ["string": "0.1.0"],
      "capabilities": [
        "files_sharing": [
          "api_enabled": true, "guest_links": ["enabled": true],
          "public": [
            "enabled": true, "password": ["enforced": true],
            "expire_date": ["enabled": true, "enforced": true, "days": 14],
          ],
        ]
      ],
    ])
    let result = try ItemSharingParser.capabilities(response)
    XCTAssertTrue(result.sharingEnabled)
    XCTAssertTrue(result.publicLinksEnabled)
    XCTAssertTrue(result.guestInvitationsEnabled)
    XCTAssertTrue(result.publicLinkPasswordSupported)
    XCTAssertTrue(result.publicLinkPasswordEnforced)
    XCTAssertTrue(result.publicLinkExpirationSupported)
    XCTAssertTrue(result.publicLinkExpirationEnforced)
    XCTAssertEqual(result.publicLinkExpirationDays, 14)
    let absent = try ItemSharingParser.capabilities(fixture.ocs(["capabilities": [:]]))
    XCTAssertFalse(absent.sharingEnabled)
    XCTAssertFalse(absent.publicLinksEnabled)
    XCTAssertFalse(absent.guestInvitationsEnabled)
  }

  func testNumericStringAndNullBooleanLookalikesNeverEnableCapabilitiesOrWeakenPolicy() throws {
    for value in [0, 1, "true", "false", "1", NSNull()] as [Any] {
      let malformed: [[String: Any]] = [
        ["api_enabled": value], ["api": value],
        ["api_enabled": true, "public": ["enabled": value]],
        ["api_enabled": true, "public": ["api_enabled": value]],
        ["api_enabled": true, "public": ["password": ["enforced": value]]],
        ["api_enabled": true, "public": ["expire_date": ["enabled": value]]],
        ["api_enabled": true, "public": ["expire_date": ["enforced": value]]],
      ]
      for sharing in malformed {
        XCTAssertThrowsError(try ItemSharingParser.capabilities(fixture.capability(sharing))) {
          XCTAssertEqual($0 as? CloudError, .invalidResponse)
        }
      }
    }
  }

  func testLegacyBooleanObjectFallbackAndExplicitFalsePrecedence() throws {
    for api in [true, ["enabled": true], ["api_enabled": true]] as [Any] {
      XCTAssertTrue(
        try ItemSharingParser.capabilities(fixture.capability(["api": api])).sharingEnabled)
    }
    let result = try ItemSharingParser.capabilities(
      fixture.capability([
        "api_enabled": false, "api": ["enabled": true],
        "public": ["enabled": true], "guest_links": ["enabled": true],
      ]))
    XCTAssertFalse(result.sharingEnabled)
    XCTAssertFalse(result.publicLinksEnabled)
    XCTAssertFalse(result.guestInvitationsEnabled)
    for days in [-1, "14", true, 1.5, 2_147_483_648] as [Any] {
      XCTAssertThrowsError(
        try ItemSharingParser.capabilities(
          fixture.capability([
            "api_enabled": true, "public": ["expire_date": ["days": days]],
          ])))
    }
    XCTAssertNil(
      try ItemSharingParser.capabilities(
        fixture.capability([
          "api_enabled": true, "public": ["expire_date": ["days": 0]],
        ])
      ).publicLinkExpirationDays)
  }

  func testMalformedGuestAdvertisementDisablesOnlyGuestSupport() throws {
    for guest in [
      true, 1, "true", NSNull(), ["enabled": 1], ["enabled": "true"], ["enabled": NSNull()],
    ] as [Any] {
      let result = try ItemSharingParser.capabilities(
        fixture.capability([
          "api_enabled": true, "public": ["enabled": true], "guest_links": guest,
        ]))
      XCTAssertTrue(result.sharingEnabled)
      XCTAssertTrue(result.publicLinksEnabled)
      XCTAssertFalse(result.guestInvitationsEnabled)
    }
  }

  func testRowsRetainUnknownKindsBitsAndOtherResourceMetadataWithoutGuessingAuthority() throws {
    var unknown = fixture.share(id: "future", source: "ancestor-id", type: 99, permissions: 64)
    unknown["item_type"] = "future-kind"
    var unspecified = fixture.share(id: "missing", source: nil)
    unspecified.removeValue(forKey: "permissions")
    let response = fixture.ocs([
      fixture.share(id: "user"), fixture.share(id: "group", type: 1),
      fixture.share(id: "public", type: 3), unknown, unspecified,
    ])
    let rows = try ItemSharingParser.rows(response, resourceID: "target")
    XCTAssertEqual(rows.map(\.kind), [.user, .group, .publicLink, .unsupported(99), .user])
    XCTAssertEqual(rows[0].permissions, .recognizedBits(1))
    XCTAssertEqual(rows[3].permissions, .unsupportedBits(64))
    XCTAssertEqual(rows[3].association, .otherResource)
    XCTAssertNil(rows[3].isFolder)
    XCTAssertEqual(rows[4].association, .unspecified)
    XCTAssertEqual(rows[4].permissions, .unspecified)
    XCTAssertEqual(rows[0].displayName, "Synthetic Person")
    XCTAssertEqual(rows[0].expiration, "2027-02-01")
    let description = String(reflecting: rows)
    XCTAssertFalse(description.contains("private-public-token"))
    XCTAssertFalse(description.contains("private-password"))
  }

  func testResourceAliasesAndOpaqueUnicodeIdentitiesStayExact() throws {
    var row = fixture.share(id: "caf\u{E9}", source: "caf\u{E9}")
    row["file_source"] = "different-legacy-id"
    var alternate = fixture.share(id: "cafe\u{301}", source: nil)
    alternate["file_source"] = "cafe\u{301}"
    let rows = try ItemSharingParser.rows(fixture.ocs([row, alternate]), resourceID: "caf\u{E9}")
    XCTAssertEqual(rows.count, 2)
    XCTAssertNotEqual(rows[0].key, rows[1].key)
    XCTAssertEqual(rows[0].association, .inspectedResource)
    XCTAssertEqual(rows[1].association, .otherResource)
    XCTAssertEqual(rows[0].resourceID, "caf\u{E9}")
    XCTAssertThrowsError(try ItemSharingParser.rows(fixture.ocs([row, row]), resourceID: "target"))
    var numeric = fixture.share()
    numeric["id"] = 42
    numeric["share_type"] = "3"
    numeric["permissions"] = "5"
    let parsed = try XCTUnwrap(
      ItemSharingParser.rows(fixture.ocs([numeric]), resourceID: "target").first)
    XCTAssertEqual(parsed.id, "42")
    XCTAssertEqual(parsed.kind, .publicLink)
    XCTAssertEqual(parsed.permissions, .recognizedBits(5))
  }

  func testMalformedRowsFailTheWholeInspectionInsteadOfBecomingEmptyOrDefaultReadAccess() throws {
    var cases: [[String: Any]] = []
    for (key, value) in [
      ("id", true), ("id", " "), ("id", String(repeating: "x", count: 4_097)),
      ("share_type", true), ("share_type", -1), ("permissions", true), ("permissions", -1),
      ("permissions", "1.5"), ("permissions", 2_147_483_648), ("path", "line\nbreak"),
      ("share_with_displayname", ["nested": "object"]),
    ] as [(String, Any)] {
      var row = fixture.share()
      row[key] = value
      cases.append(row)
    }
    for row in cases {
      XCTAssertThrowsError(try ItemSharingParser.rows(fixture.ocs([row]), resourceID: "target")) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    for data in [NSNull(), [:], "not a collection", ["not a row"]] as [Any] {
      XCTAssertThrowsError(try ItemSharingParser.rows(fixture.ocs(data), resourceID: "target"))
    }
  }

  func testHTTPAndOCSStatusAreRequiredAndErrorsContainNoResponseSecrets() throws {
    for status in [403, "404", 997] as [Any] {
      do {
        _ = try ItemSharingParser.rows(
          fixture.ocs([], status: status, message: "private-response-secret"), resourceID: "target")
        XCTFail("An OCS error cannot become an empty permission list.")
      } catch {
        XCTAssertTrue(error is ItemSharingError)
        XCTAssertFalse(String(reflecting: error).contains("private-response-secret"))
        XCTAssertFalse(error.localizedDescription.contains("private-response-secret"))
      }
    }
    for status in [true, NSNull(), "unknown", -1] as [Any] {
      XCTAssertThrowsError(
        try ItemSharingParser.rows(fixture.ocs([], status: status), resourceID: "target")
      ) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    let missing = HTTPResponse(status: 200, body: Data(#"{"ocs":{"data":[]}}"#.utf8))
    XCTAssertThrowsError(try ItemSharingParser.rows(missing, resourceID: "target"))
    XCTAssertTrue(
      try ItemSharingParser.rows(fixture.ocs([], status: "200"), resourceID: "target").isEmpty)
    let invalid = HTTPResponse(status: 200, body: Data([0xFF, 0xFE]))
    XCTAssertThrowsError(try ItemSharingParser.rows(invalid, resourceID: "target"))
    let http = HTTPResponse(status: 302, body: Data("private-response-secret".utf8))
    XCTAssertThrowsError(try ItemSharingParser.rows(http, resourceID: "target")) {
      XCTAssertEqual($0 as? CloudError, .http(302))
    }
  }

  func testExplicitContinuationAndMismatchedTotalsNeverBecomeCompleteLists() throws {
    for meta in [
      ["next": "private-next-token"], ["nextLink": "private-next-token"], ["totalitems": 1],
    ] as [[String: Any]] {
      XCTAssertThrowsError(
        try ItemSharingParser.rows(fixture.ocs([], extraMeta: meta), resourceID: "target"))
    }
    XCTAssertTrue(
      try ItemSharingParser.rows(
        fixture.ocs([], extraMeta: ["totalitems": 0]), resourceID: "target"
      ).isEmpty)
    XCTAssertEqual(
      try ItemSharingParser.rows(
        fixture.ocs(
          [fixture.share()], extraMeta: ["totalitems": "", "next": NSNull(), "nextLink": ""]),
        resourceID: "target"
      ).count, 1)
    XCTAssertEqual(
      try ItemSharingParser.rows(
        fixture.ocs([fixture.share()], extraMeta: ["totalitems": "1"]), resourceID: "target"
      ).count, 1)
  }

  func testRowCountAndBodyBoundsAreIndependentOfTheTransport() throws {
    let rows = (0..<ItemSharingParser.maximumRows).map {
      ["id": "share\($0)", "share_type": 0] as [String: Any]
    }
    XCTAssertEqual(
      try ItemSharingParser.rows(fixture.ocs(rows), resourceID: "target").count,
      ItemSharingParser.maximumRows)
    XCTAssertThrowsError(
      try ItemSharingParser.rows(
        fixture.ocs(rows + [["id": "overflow", "share_type": 0]]), resourceID: "target"))
    let oversizedRows = HTTPResponse(
      status: 200, body: Data(repeating: 32, count: ItemSharingClient.maximumShareBytes + 1))
    XCTAssertThrowsError(try ItemSharingParser.rows(oversizedRows, resourceID: "target")) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
    let oversizedCapabilities = HTTPResponse(
      status: 200, body: Data(repeating: 32, count: ItemSharingClient.maximumCapabilityBytes + 1))
    XCTAssertThrowsError(try ItemSharingParser.capabilities(oversizedCapabilities)) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
  }
}
