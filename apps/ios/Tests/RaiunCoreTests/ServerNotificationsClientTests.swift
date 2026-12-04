import Foundation
import XCTest

@testable import RaiunCore

final class ServerNotificationsClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!
  private let credential = AccessCredential.bearer("synthetic-notifications-token")

  func testOneFixedPrefixBoundedReadHasNoNavigationOrMutationRequest() async throws {
    let transport = SearchFixtureTransport([try response([row(id: 42)])])
    let result = try await client(transport).list(credential: credential)
    XCTAssertEqual(result.map(\.id), ["42"])
    XCTAssertEqual(result.first?.subject, "New share")
    XCTAssertEqual(result.first?.message, "A message")
    XCTAssertEqual(result.first?.isShare, true)
    let requests = await transport.recorded()
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(bounds, [2_097_152])
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(
      request.url?.absoluteString,
      "https://cloud.example.test/install/ocs/v2.php/apps/notifications/api/v1/notifications")
    XCTAssertNil(request.url?.query)
    XCTAssertNil(request.httpBody)
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertEqual(request.value(forHTTPHeaderField: "OCS-APIRequest"), "true")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertEqual(
      request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-notifications-token")
  }

  func testExplicitNullEmptyListAndEmpty204AreTheOnlyEmptySuccessForms() throws {
    for code in [100, 200] {
      XCTAssertTrue(try parse(#"{"ocs":{"meta":{"statuscode":\#(code)},"data":null}}"#).isEmpty)
      XCTAssertTrue(try parse(#"{"ocs":{"meta":{"statuscode":\#(code)},"data":[]}}"#).isEmpty)
    }
    XCTAssertTrue(
      try ServerNotificationsParser.parse(HTTPResponse(status: 204, body: Data())).isEmpty)
    for body in [
      "", " ", "null", "{}", #"{"ocs":{"meta":{"statuscode":200}}}"#,
      #"{"ocs":{"meta":{},"data":null}}"#,
      #"{"ocs":{"meta":{"statuscode":true},"data":[]}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":{}}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":""}}"#,
      #"{"ocs":{"meta":{"statuscode":200},"data":[null]}}"#,
    ] {
      XCTAssertThrowsError(try parse(body)) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    XCTAssertThrowsError(
      try ServerNotificationsParser.parse(HTTPResponse(status: 204, body: Data(" ".utf8))))
    XCTAssertThrowsError(try parse(#"{"ocs":{"meta":{"statuscode":403},"data":null}}"#)) {
      XCTAssertEqual($0 as? ServerNotificationsError, .ocs(403))
    }
  }

  func testKnownRichLabelsArePlainTextAndSubstitutionNeverRevisitsInsertedTokens() throws {
    var rich = row(id: "rich")
    rich["messageRich"] = "{user} shared {resource}; {user} in {space}: {virus}"
    rich["messageRichParameters"] = [
      "user": ["displayname": "A {resource}"], "resource": ["name": "<Notes>"],
      "space": ["name": "Shared"], "virus": ["name": "<scan>"],
      "link": ["url": "https://outside.example.invalid/ignored"],
    ]
    rich["link"] = "https://outside.example.invalid/not-navigation-authority"
    let result = try ServerNotificationsParser.parse(response([rich])).first
    XCTAssertEqual(
      result?.message, "A {resource} shared <Notes>; A {resource} in Shared: <scan>")
    rich["messageRich"] = "Missing {unknown} and {token}"
    XCTAssertEqual(
      try ServerNotificationsParser.parse(response([rich])).first?.message, "A message")
    rich["message"] = ""
    XCTAssertEqual(
      try ServerNotificationsParser.parse(response([rich])).first?.message,
      "Missing {unknown} and {token}")
    rich["messageRich"] = ""
    rich["message"] = "Line one\nLine two <b>literal</b>"
    XCTAssertEqual(
      try ServerNotificationsParser.parse(response([rich])).first?.message,
      "Line one\nLine two <b>literal</b>")
  }

  func testOpaqueStringAndExactNumericIDsStayDistinctWithoutUnicodeNormalization() throws {
    let values = try parse(
      """
      {"ocs":{"meta":{"statuscode":"200"},"data":[
      {"notification_id":18446744073709551615,"datetime":"2026-10-03T12:00:00Z"},
      {"notification_id":9007199254740993,"datetime":"2026-10-03T12:00:00Z"},
      {"notification_id":"042","datetime":"2026-10-03T12:00:00Z"},
      {"notification_id":"é","datetime":"2026-10-03T12:00:00Z"},
      {"notification_id":"e\u{0301}","datetime":"2026-10-03T12:00:00Z"}]}}
      """)
    XCTAssertEqual(values.count, 5)
    XCTAssertTrue(values.contains { $0.id == "18446744073709551615" })
    XCTAssertTrue(values.contains { $0.id == "9007199254740993" })
    XCTAssertEqual(Set(values.map(\.key)).count, 5)
    XCTAssertEqual(values.suffix(2).map(\.key), [Data("e\u{0301}".utf8), Data("é".utf8)])
    XCTAssertThrowsError(
      try ServerNotificationsParser.parse(response([row(id: 42), row(id: "42")])))
    for id in ["true", "-1", "1.5", "18446744073709551616", "null", "{}"] {
      XCTAssertThrowsError(
        try parse(
          """
          {"ocs":{"meta":{"statuscode":200},"data":[
          {"notification_id":\(id),"datetime":"2026-10-03T12:00:00Z"}]}}
          """))
    }
  }

  func testDatesSortByInstantWithFractionalSecondsOffsetsAndByteStableTies() throws {
    let rows = [
      row(id: "old", time: "2026-10-03T12:00:00+02:00"),
      row(id: "b", time: "2026-10-03T11:00:00Z"),
      row(id: "fractional", time: "2026-10-03T11:00:00.250Z"),
      row(id: "a", time: "2026-10-03T11:00:00Z"),
    ]
    XCTAssertEqual(
      try ServerNotificationsParser.parse(response(rows)).map(\.id),
      ["fractional", "a", "b", "old"])
    var invalid = row(id: "bad")
    invalid["datetime"] = "not a timestamp"
    XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
  }

  func testRowTextParameterAndExpansionBoundsRefuseMalformedOrOversizedMetadata() throws {
    for field in [
      "notification_id", "subject", "message", "messageRich", "object_type", "datetime",
    ] {
      var invalid = row(id: "bad")
      invalid[field] = ["not": "text"]
      XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
    }
    for (field, value) in [
      ("notification_id", " "), ("notification_id", "line\nnext"),
      ("notification_id", String(repeating: "a", count: 1_025)),
      ("subject", String(repeating: "a", count: 4_097)),
      ("message", "Control\u{0000}"), ("object_type", String(repeating: "a", count: 257)),
    ] {
      var invalid = row(id: "bad")
      invalid[field] = value
      XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
    }
    var invalid = row(id: "bad")
    invalid["messageRichParameters"] = "not an object"
    XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
    invalid["messageRichParameters"] = ["user": ["displayname": 12]]
    XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
    invalid["messageRichParameters"] = Dictionary(
      uniqueKeysWithValues: (0..<65).map { ("key\($0)", ["name": "value"]) })
    XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
    invalid["messageRichParameters"] = [
      "user": ["displayname": String(repeating: "a", count: 4_096)]
    ]
    invalid["messageRich"] = "{user}{user}{user}"
    XCTAssertThrowsError(try ServerNotificationsParser.parse(response([invalid])))
  }

  func testBodyAndRowLimitsRefuseOversizeInsteadOfSilentlyReturningAPrefix() throws {
    XCTAssertThrowsError(
      try ServerNotificationsParser.parse(
        HTTPResponse(status: 200, body: Data(repeating: 32, count: 2_097_153)))
    ) { XCTAssertEqual($0 as? CloudError, .responseTooLarge) }
    let minimal: [[String: Any]] = (0..<10_001).map {
      ["notification_id": "\($0)", "datetime": "2026-10-03T12:00:00Z"]
    }
    XCTAssertThrowsError(try ServerNotificationsParser.parse(response(minimal)))
    let admitted = try ServerNotificationsParser.parse(response(Array(minimal.prefix(10_000))))
    XCTAssertEqual(admitted.count, 10_000)
  }

  func testHTTPRefusalsRedirectAndPartialResponseNeverBecomeEmptyInbox() async throws {
    for status in [201, 206, 301, 302, 401, 403, 404, 500] {
      let transport = SearchFixtureTransport([HTTPResponse(status: status, body: Data())])
      do {
        _ = try await client(transport).list(credential: credential)
        XCTFail("An HTTP failure became an empty inbox")
      } catch { XCTAssertEqual(error as? CloudError, .http(status)) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
    XCTAssertThrowsError(
      try ServerNotificationsParser.parse(
        HTTPResponse(status: 200, body: response([]).body, contentRange: "bytes 0-1/9")))
  }

  func testInvalidAccountOriginCredentialAndCancelledTaskDoNotEnterTransport() async throws {
    let transport = SearchFixtureTransport([])
    for account in [
      CloudAccount(id: "", server: server, displayName: "Synthetic"),
      CloudAccount(
        id: "a", server: URL(string: "http://cloud.example.test")!, displayName: "Synthetic"),
      CloudAccount(
        id: "a", server: URL(string: "https://cloud.example.test?query=1")!,
        displayName: "Synthetic"),
    ] {
      do {
        _ = try await ServerNotificationsClient(account: account, transport: transport)
          .list(credential: credential)
        XCTFail("An invalid account endpoint entered the transport")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    }
    do {
      _ = try await client(transport).list(credential: .bearer("invalid\n"))
      XCTFail("An invalid credential entered the transport")
    } catch { XCTAssertEqual(error as? CloudError, .invalidCredential) }
    let checked = client(transport)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await checked.list(credential: .bearer("synthetic-notifications-token"))
    }
    do {
      _ = try await cancelled.value
      XCTFail("A cancelled operation returned data")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testCancellationAfterTransportRefusesAnOtherwiseValidInbox() async throws {
    let transport = SearchFixtureTransport([try response([row(id: "late")])], cancelAtRequest: 1)
    let checked = client(transport)
    let task = Task {
      try await checked.list(credential: .bearer("synthetic-notifications-token"))
    }
    do {
      _ = try await task.value
      XCTFail("Cancellation after the response must not publish metadata")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  private func client(_ transport: any HTTPTransport) -> ServerNotificationsClient {
    ServerNotificationsClient(
      account: CloudAccount(id: "notification-account", server: server, displayName: "Synthetic"),
      transport: transport)
  }

  private func row(id: Any, time: String = "2026-10-03T12:00:00Z") -> [String: Any] {
    [
      "notification_id": id, "subject": "New share", "message": "A message",
      "datetime": time, "object_type": "share",
    ]
  }

  private func response(_ rows: [[String: Any]]) throws -> HTTPResponse {
    let ocs: [String: Any] = ["meta": ["statuscode": 200], "data": rows]
    return HTTPResponse(
      status: 200,
      body: try JSONSerialization.data(withJSONObject: ["ocs": ocs]))
  }

  private func parse(_ source: String) throws -> [ServerNotification] {
    try ServerNotificationsParser.parse(HTTPResponse(status: 200, body: Data(source.utf8)))
  }
}
