import Foundation
import XCTest

@testable import RaiunCore

final class PublicLinkPolicyTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self

  func testProtectedDraftPolicyUsesUTF8BoundsAndRedactsDescriptions() throws {
    let capabilities = try capability()
    XCTAssertNoThrow(
      try PublicLinkPolicy.validate(.init(password: " password "), capabilities: capabilities))
    XCTAssertThrowsError(
      try PublicLinkPolicy.validate(.init(password: "  "), capabilities: capabilities)
    ) {
      XCTAssertEqual($0 as? PublicLinkError, .passwordRequired)
    }
    for draft in [
      PublicLinkDraft(label: String(repeating: "é", count: 129), password: "valid"),
      PublicLinkDraft(password: String(repeating: "é", count: 2_049)),
      PublicLinkDraft(label: "line\nfeed", password: "valid"),
      PublicLinkDraft(password: "has\tcontrol"),
    ] {
      XCTAssertThrowsError(try PublicLinkPolicy.validate(draft, capabilities: capabilities)) {
        XCTAssertEqual($0 as? PublicLinkError, .invalidDraft)
      }
    }
    let draft = PublicLinkDraft(label: "private-label", password: "private-password")
    XCTAssertFalse(String(describing: draft).contains("private"))
    XCTAssertFalse(String(reflecting: draft).contains("private"))
    let link = TransientPublicLink(URL(string: "https://public.example.test/s/private-token")!)
    XCTAssertFalse(String(describing: link).contains("private-token"))
    XCTAssertFalse(String(reflecting: link).contains("private-token"))
    XCTAssertEqual(link.urlForUserAction().lastPathComponent, "private-token")
  }

  func testExpirationIsAnExactFutureUTCDateWithEnforcedDayLimit() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let today = calendar.startOfDay(for: now)
    func date(_ days: Int) -> String {
      let parts = calendar.dateComponents(
        [.year, .month, .day], from: today.addingTimeInterval(Double(days) * 86_400))
      return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
    let enforced = try capability(expiration: ["enabled": true, "enforced": true, "days": 7])
    for expiry in [date(1), date(7)] {
      XCTAssertNoThrow(
        try PublicLinkPolicy.validate(
          .init(password: "valid", expiryString: expiry), capabilities: enforced, now: now))
    }
    for expiry in [
      nil, date(0), date(-1), date(8), "2027-02-29", "2027-2-01", "2027-01-01Z", "２０２７-01-01",
    ] {
      XCTAssertThrowsError(
        try PublicLinkPolicy.validate(
          .init(password: "valid", expiryString: expiry), capabilities: enforced, now: now))
    }
    let optional = try capability(expiration: ["enabled": true, "enforced": false, "days": 7])
    XCTAssertNoThrow(
      try PublicLinkPolicy.validate(
        .init(password: "valid", expiryString: date(8)), capabilities: optional, now: now))
    XCTAssertNoThrow(
      try PublicLinkPolicy.validate(.init(password: "valid"), capabilities: optional, now: now))
    XCTAssertThrowsError(
      try PublicLinkPolicy.validate(
        .init(password: "valid", expiryString: date(1)), capabilities: capability(), now: now))
  }

  func testCreationRequiresExplicitPublicAndPasswordAdvertisement() throws {
    let cases: [[String: Any]] = [
      ["api_enabled": false],
      ["api_enabled": true],
      ["api_enabled": true, "public": ["enabled": true]],
      ["api_enabled": true, "public": ["enabled": false, "password": ["enforced": false]]],
    ]
    for sharing in cases {
      let capabilities = try ItemSharingParser.capabilities(fixture.capability(sharing))
      XCTAssertThrowsError(
        try PublicLinkPolicy.validate(.init(password: "valid"), capabilities: capabilities)
      ) {
        XCTAssertEqual($0 as? PublicLinkError, .unsupported)
      }
    }
  }

  func testManagedRolesMustBeKnownDirectPublicLinksOfTheCorrectItemKind() throws {
    for folder in [false, true] {
      let item = fixture.item(folder: folder)
      for mask in [0, 1, 2, 3, 4, 5, 15, 16, 31, 32] {
        var share = fixture.share(type: 3, permissions: mask)
        share["item_type"] = folder ? "folder" : "file"
        let rows = try ItemSharingParser.rows(fixture.ocs([share]), resourceID: item.id)
        if (folder ? [1, 4, 5, 15] : [1, 3]).contains(mask) {
          XCTAssertNoThrow(try PublicLinkPolicy.managedRow(rows, shareID: "42", item: item))
        } else {
          XCTAssertThrowsError(try PublicLinkPolicy.managedRow(rows, shareID: "42", item: item))
        }
      }
    }
    var variants = [
      fixture.share(type: 0), fixture.share(source: "inherited", type: 3),
      fixture.share(source: nil, type: 3),
    ]
    var unknown = fixture.share(type: 3)
    unknown.removeValue(forKey: "item_type")
    variants.append(unknown)
    unknown = fixture.share(type: 3)
    unknown.removeValue(forKey: "permissions")
    variants.append(unknown)
    for share in variants {
      let rows = try ItemSharingParser.rows(fixture.ocs([share]), resourceID: "target")
      XCTAssertThrowsError(
        try PublicLinkPolicy.managedRow(rows, shareID: "42", item: fixture.item()))
    }
    let rows = try ItemSharingParser.rows(
      fixture.ocs([fixture.share(id: "é", type: 3)]), resourceID: "target")
    XCTAssertThrowsError(
      try PublicLinkPolicy.managedRow(rows, shareID: "e\u{301}", item: fixture.item()))
  }

  func testOpaqueIdentifiersAndServerBaseRemainByteExact() throws {
    let composed = "caf\u{00e9}"
    let decomposed = "cafe\u{0301}"
    let item = fixture.item()
    let rows = try ItemSharingParser.rows(
      fixture.ocs([fixture.share(id: composed, type: 3)]), resourceID: item.id)
    XCTAssertNoThrow(try PublicLinkPolicy.managedRow(rows, shareID: composed, item: item))
    XCTAssertThrowsError(try PublicLinkPolicy.managedRow(rows, shareID: decomposed, item: item))
    let otherSource = try ItemSharingParser.rows(
      fixture.ocs([fixture.share(source: decomposed, type: 3)]), resourceID: composed)
    XCTAssertEqual(otherSource.first?.association, .otherResource)
    let server = URL(string: "https://cloud.example.test/caf%C3%A9")!
    var request = try PublicLinkActionPolicy.request(
      server: server,
      fields: ["space": "target", "shareType": "3", "permissions": "1", "password": "valid"],
      credential: fixture.credential)
    request.url = URL(
      string: request.url!.absoluteString.replacingOccurrences(of: "caf%C3%A9", with: "cafe%CC%81"))
    XCTAssertThrowsError(try PublicLinkActionPolicy.admit(request, server: server))
  }

  func testActionRouteAndFormAreCanonicalAndDoNotBroadenDAVAdmission() throws {
    let server = URL(string: "https://cloud.example.test/base")!
    let request = try PublicLinkActionPolicy.request(
      server: server, shareID: "share/id%+?é", credential: fixture.credential)
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://cloud.example.test/base/ocs/v2.php/apps/files_sharing/api/v1/shares/share%2Fid%25%2B%3F%C3%A9?format=json"
    )
    XCTAssertThrowsError(try EndpointPolicy.validate(request.url!))
    XCTAssertNoThrow(try PublicLinkActionPolicy.admit(request, server: server))
    let fields = [
      "space": "id+/é&=", "shareType": "3", "permissions": "1", "password": " pass+&word ",
    ]
    let post = try PublicLinkActionPolicy.request(
      server: server, fields: fields, credential: fixture.credential)
    let body = String(data: post.httpBody!, encoding: .utf8)!
    XCTAssertTrue(body.contains("space=id%2B%2F%C3%A9%26%3D"))
    XCTAssertTrue(body.contains("password=%20pass%2B%26word%20"))
    XCTAssertFalse(body.contains("+"))
    for id in ["", " ", ".", "..", "a/../b", "a//b", "a\\b", "a\nb"] {
      XCTAssertThrowsError(
        try PublicLinkActionPolicy.request(
          server: server, shareID: id, credential: fixture.credential))
    }
    var invalid = post
    invalid.httpBody = Data((body + "&permissions=1").utf8)
    XCTAssertThrowsError(try PublicLinkActionPolicy.admit(invalid, server: server))
    invalid = post
    invalid.httpBody = PublicLinkActionPolicy.form(
      fields.merging(["permissions": "3"]) { _, new in new })
    XCTAssertThrowsError(try PublicLinkActionPolicy.admit(invalid, server: server))
    invalid = post
    invalid.setValue("session=private", forHTTPHeaderField: "Cookie")
    XCTAssertThrowsError(try PublicLinkActionPolicy.admit(invalid, server: server))
  }

  private func capability(expiration: [String: Any] = [:]) throws -> ItemSharingCapabilities {
    try ItemSharingParser.capabilities(
      fixture.capability([
        "api_enabled": true,
        "public": ["enabled": true, "password": ["enforced": false], "expire_date": expiration],
      ]))
  }
}
