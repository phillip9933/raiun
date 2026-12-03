import Foundation
import XCTest

@testable import RaiunCore

final class RecipientSearchParserTests: XCTestCase {
  private let fixture = RecipientSearchFixtures.self

  func testExactFirstDedupeKeepsKindsAndOpaqueUnicodeIDsDistinct() throws {
    let context = fixture.context()
    let response = ItemSharingFixtures.ocs([
      "exact": [
        "users": [fixture.row("café", label: "Exact person", info: "Design")],
        "groups": [fixture.row("team", type: 1)],
        "remotes": [fixture.row("remote")],
      ],
      "users": [
        fixture.row("café", label: "Duplicate"), fixture.row("cafe\u{301}"),
        fixture.row("team"),
      ],
      "groups": [fixture.row("team", type: 1), fixture.row("other", type: 1)],
      "remotes": ["not an internal recipient"],
      "@odata.nextLink": "https://untrusted.example.test/next",
    ])
    let page = try RecipientSearchParser.parse(response, context: context)
    XCTAssertEqual(page.status, .firstPageRefineSearch)
    XCTAssertEqual(page.context.id, context.id)
    XCTAssertEqual(page.recipients.map(\.kind), [.user, .group, .user, .user, .group])
    XCTAssertEqual(
      page.recipients.map { Data($0.id.utf8) },
      ["café", "team", "cafe\u{301}", "team", "other"].map { Data($0.utf8) })
    XCTAssertEqual(Set(page.recipients.map(\.key)).count, 5)
    XCTAssertEqual(page.recipients.map(\.exact), [true, true, false, false, false])
    XCTAssertEqual(page.recipients.first?.label, "Exact person")
    XCTAssertEqual(page.recipients.first?.additionalInfo, "Design")
    XCTAssertTrue(page.recipients.allSatisfy { $0.context.id == context.id })
    XCTAssertEqual(page.recipients.last?.label, "other")
  }

  func testEmptySupportedBucketsAreOnlyAnEmptyFirstPage() throws {
    for data in [
      ["users": [], "groups": []], ["exact": ["groups": []]],
      ["users": [], "next": "https://untrusted.example.test/more"],
    ] as [[String: Any]] {
      let page = try fixture.parse(data)
      XCTAssertTrue(page.recipients.isEmpty)
      XCTAssertEqual(page.status, .firstPageRefineSearch)
    }
    for data in [[:], ["remotes": []], ["exact": [:]]] as [[String: Any]] {
      XCTAssertThrowsError(try fixture.parse(data))
    }
  }

  func testMalformedInternalBucketsAndRowsFailInsteadOfBecomingMissingRecipients() throws {
    let invalidRows: [Any] = [
      "row", [String: Any](), ["value": "wrong"], ["value": ["shareWith": " "]],
      ["value": ["shareWith": true]], ["value": ["shareWith": "line\nbreak"]],
      ["value": ["shareWith": String(repeating: "x", count: 4_097)]],
      fixture.row("person", type: 1), fixture.row("person", type: true),
      fixture.row("person", type: "0.0"),
      ["label": ["nested": "wrong"], "value": ["shareWith": "person"]],
      ["value": ["shareWith": "person", "shareWithAdditionalInfo": ["nested": "wrong"]]],
    ]
    for row in invalidRows {
      XCTAssertThrowsError(try fixture.parse(["users": [fixture.row("valid"), row]])) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    for data in [
      ["users": NSNull()], ["groups": "wrong"], ["exact": NSNull()],
      ["exact": ["users": true]],
    ] as [[String: Any]] {
      XCTAssertThrowsError(try fixture.parse(data))
    }
  }

  func testStrictEnvelopeStatusAndBoundedResponsesNeverExposeServerText() throws {
    let malformed: [HTTPResponse] = [
      .init(status: 200, body: Data("private-server-text".utf8)),
      ItemSharingFixtures.ocs(["users": []], status: true),
      ItemSharingFixtures.ocs(["users": []], status: "100.0"),
      ItemSharingFixtures.ocs([]),
      .init(status: 200, body: Data("{\"ocs\":{\"data\":{\"users\":[]}}}".utf8)),
      .init(status: 206, body: Data()),
      .init(
        status: 200, body: ItemSharingFixtures.ocs(["users": []]).body,
        contentRange: "bytes 0-1/10"),
    ]
    for response in malformed {
      XCTAssertThrowsError(try RecipientSearchParser.parse(response, context: fixture.context())) {
        XCTAssertTrue($0 is CloudError)
        XCTAssertFalse($0.localizedDescription.contains("private-server-text"))
      }
    }
    XCTAssertThrowsError(
      try RecipientSearchParser.parse(
        ItemSharingFixtures.ocs(["users": []], status: 403, message: "private-denial"),
        context: fixture.context())
    ) {
      XCTAssertEqual($0 as? ItemSharingError, .ocs(403))
      XCTAssertFalse($0.localizedDescription.contains("private-denial"))
    }
    let oversized = HTTPResponse(
      status: 200,
      body: Data(repeating: 32, count: RecipientSearchParser.maximumBytes + 1))
    XCTAssertThrowsError(try RecipientSearchParser.parse(oversized, context: fixture.context())) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
    XCTAssertThrowsError(
      try fixture.parse([
        "users": Array(repeating: fixture.row("duplicate"), count: 201)
      ])
    ) { XCTAssertEqual($0 as? CloudError, .responseTooLarge) }
  }

  func testOptionalMetadataFallbackAndNumericTypeAreExplicit() throws {
    let page = try fixture.parse([
      "users": [
        ["label": NSNull(), "value": ["shareWith": " A+B/%2F ", "shareType": "0"]],
        ["label": " ", "value": ["shareWith": "second"]],
      ]
    ])
    XCTAssertEqual(page.recipients.first?.id, " A+B/%2F ")
    XCTAssertEqual(page.recipients.first?.label, " A+B/%2F ")
    XCTAssertEqual(page.recipients.last?.label, "second")
  }

  func testCancelledParserDoesNotPublishAPage() async {
    let task = Task { () throws -> RecipientSearchPage in
      withUnsafeCurrentTask { $0?.cancel() }
      return try RecipientSearchFixtures.parse(["users": []])
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled parser published recipients")
    } catch { XCTAssertTrue(error is CancellationError) }
  }
}

enum RecipientSearchFixtures {
  static func context() -> RecipientSearchContext {
    RecipientSearchContext(
      id: UUID(), accountID: ItemSharingFixtures.account.id,
      server: ItemSharingFixtures.server, query: "person", space: ItemSharingFixtures.space,
      resourceID: "target", itemURL: ItemSharingFixtures.item().url, isFolder: false)
  }

  static func row(_ id: String, type: Any? = nil, label: String? = nil, info: String? = nil)
    -> [String: Any]
  {
    var value: [String: Any] = ["shareWith": id]
    if let type { value["shareType"] = type }
    if let info { value["shareWithAdditionalInfo"] = info }
    var row: [String: Any] = ["value": value]
    if let label { row["label"] = label }
    return row
  }

  static func parse(_ data: [String: Any]) throws -> RecipientSearchPage {
    try RecipientSearchParser.parse(ItemSharingFixtures.ocs(data), context: context())
  }
}
