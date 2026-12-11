import Foundation
import XCTest

@testable import RaiunCore

private actor InventoryTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAt: Int?

  init(_ responses: [HTTPResponse], cancelAt: Int? = nil) {
    self.responses = responses
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
  func recordedBounds() -> [Int] { bounds }
}

final class FavoriteInventoryTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Synthetic")
  }
  private var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/storage"),
      rootItemID: "root")
  }
  private var endpoint: URL {
    server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true)
  }
  private var credential: AccessCredential { .bearer("synthetic-token") }

  func testClientDiscoversSupportAndSpacesBeforeCompleteFileIDOnlyReport() async throws {
    let reply = report(
      [row("/remote.php/dav/spaces/storage/A%2BB.txt", id: "storage$id!/name")],
      range: "items 0-0/1")
    let transport = InventoryTransport([capability(), discovery(), reply])
    let result = try await FavoriteInventoryClient(account: account, transport: transport).snapshot(
      credential: credential)
    XCTAssertEqual(result.accountID, account.id)
    XCTAssertEqual(result.server, account.server)
    XCTAssertEqual(result.spaces, [space])
    XCTAssertEqual(result.locators.first?.resourceID, "storage$id!/name")
    XCTAssertNil(result.locators.first?.sortMetadata)
    let location = try XCTUnwrap(result.locators.first?.url)
    XCTAssertEqual(location.lastPathComponent, "A+B.txt")
    XCTAssertEqual(location.cloudPathSegments, space.davRoot.cloudPathSegments + ["A+B.txt"])
    XCTAssertEqual(
      URLComponents(url: location, resolvingAgainstBaseURL: false)?.percentEncodedPath,
      "/dav/spaces/storage/A%2BB.txt")
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "REPORT"])
    XCTAssertEqual(requests.last?.url, endpoint)
    let body = try XCTUnwrap(String(data: try XCTUnwrap(requests.last?.httpBody), encoding: .utf8))
    XCTAssertTrue(body.contains("<oc:fileid/>"))
    XCTAssertTrue(body.contains("<oc:pattern>is:favorite</oc:pattern>"))
    XCTAssertTrue(body.contains("<oc:limit>100001</oc:limit>"))
    XCTAssertFalse(body.contains("resourcetype"))
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token"
      })
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(bounds.last, 32 * 1_024 * 1_024)
  }

  func testUnsolicitedSuccessfulDAVPropertiesProvideOptionalSortHints() throws {
    let extraProperties = """
      <d:getlastmodified>Thu, 01 Jan 1970 00:00:30 GMT</d:getlastmodified>
      <d:creationdate>1970-01-01T00:00:20.500Z</d:creationdate>
      <d:getcontentlength>0</d:getcontentlength>
      <d:getcontenttype>Text/Plain; charset=utf-8</d:getcontenttype>
      <d:resourcetype/>
      """
    let enriched = row().replacingOccurrences(of: "</d:prop>", with: extraProperties + "</d:prop>")
    let locator = try XCTUnwrap(parse(report([enriched], range: "*/1")).locators.first)
    let hints = try XCTUnwrap(locator.sortMetadata)
    XCTAssertEqual(hints.modifiedAt, Date(timeIntervalSince1970: 30))
    XCTAssertEqual(hints.createdAt, Date(timeIntervalSince1970: 20.5))
    XCTAssertEqual(hints.byteCount, 0)
    XCTAssertEqual(hints.contentType, "text/plain")

    let identityOnly = try XCTUnwrap(parse(report([row()], range: "*/1")).locators.first)
    XCTAssertNil(identityOnly.sortMetadata)
    XCTAssertEqual(locator, identityOnly)
    XCTAssertEqual(Set([locator, identityOnly]).count, 1)
  }

  func testMalformedAndUnavailableSortHintsLeaveLocatorUsable() throws {
    let extraProperties = """
      <oc:getlastmodified>Thu, 01 Jan 1970 00:00:30 GMT</oc:getlastmodified>
      <d:creationdate>yesterday</d:creationdate>
      <d:getcontentlength><d:value/>12</d:getcontentlength>
      <d:getcontenttype>bad type/plain</d:getcontenttype>
      """
    let unavailable = """
      <d:propstat><d:prop><d:getlastmodified/></d:prop>
      <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
      """
    let enriched = row()
      .replacingOccurrences(of: "</d:prop>", with: extraProperties + "</d:prop>")
      .replacingOccurrences(of: "</d:response>", with: unavailable + "</d:response>")
    let locator = try XCTUnwrap(parse(report([enriched], range: "*/1")).locators.first)
    XCTAssertEqual(locator.resourceID, "target")
    XCTAssertNil(locator.sortMetadata)
    for invalidSize in ["-1", "9223372036854775808"] {
      let invalid = row().replacingOccurrences(
        of: "</d:prop>", with: "<d:getcontentlength>\(invalidSize)</d:getcontentlength></d:prop>")
      XCTAssertNil(try parse(report([invalid], range: "*/1")).locators.first?.sortMetadata)
    }
  }

  func testEmptyInventoryCanOmitRangeButMalformedOrPartialTotalsNeverEstablishAbsence() throws {
    XCTAssertTrue(try parse(report([], range: nil)).locators.isEmpty)
    XCTAssertTrue(try parse(report([], range: "items 0-0/0")).locators.isEmpty)
    XCTAssertTrue(try parse(report([], range: "*/0")).locators.isEmpty)
    let valid = row()
    for range in [
      nil, "", "invalid/1", "items 0-0/2", "items 0-0/*", "items 0-0/100001",
      "items 0-0/1, items 0-0/1", "items 0-0/999999999999999999999999",
    ] as [String?] {
      XCTAssertThrowsError(try parse(report([valid], range: range))) {
        XCTAssertEqual($0 as? FavoriteInventoryError, .incompleteResponse)
      }
    }
    for range in ["invalid", "items 0-0/1", "items 0-0/*"] {
      XCTAssertThrowsError(try parse(report([], range: range)))
    }
    XCTAssertEqual(try parse(report([valid], range: "0-0/1")).locators.count, 1)
    XCTAssertEqual(try parse(report([valid], range: "*/1")).locators.count, 1)
  }

  func testRawFixtureHeadersAreIndependentlyBoundedAndRejectControls() throws {
    for range in [
      String(repeating: "a", count: 257), String(repeating: "é", count: 129), "items 0-0/1\n",
      "items\t0-0/1", "items 0-0/1\u{0}",
    ] {
      XCTAssertThrowsError(try parse(report([row()], range: range))) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
  }

  func testMixedDAVAliasesAndLiteralPlusResolveToOneCanonicalOwningSpace() throws {
    let result = try parse(
      report(
        [
          row("/remote.php/dav/spaces/storage/A%2BB", id: "one"),
          row("/dav/spaces/storage/Folder/", id: "two"),
        ], range: "items 0-1/2"))
    XCTAssertEqual(result.locators.count, 2)
    XCTAssertEqual(result.locators[0].url.lastPathComponent, "A+B")
    XCTAssertEqual(result.locators[1].url.lastPathComponent, "Folder")
    XCTAssertTrue(result.locators.allSatisfy { $0.space == space })
  }

  func testOpaqueIdentitiesAndOwningPathsKeepTheirExactUnicodeBytes() throws {
    let composed = "\u{E9}"
    let decomposed = "e\u{301}"
    let result = try parse(
      report(
        [
          row("/dav/spaces/storage/one", id: composed),
          row("/dav/spaces/storage/two", id: decomposed),
        ], range: "items 0-1/2"))
    XCTAssertEqual(result.locators.count, 2)
    let first = FavoriteLocator(
      accountID: account.id, space: space, resourceID: composed, url: result.locators[0].url)
    let second = FavoriteLocator(
      accountID: account.id, space: space, resourceID: decomposed, url: result.locators[0].url)
    XCTAssertEqual(Set([first, second]).count, 2)

    let unicodeSpace = CloudSpace(
      id: "unicode", name: "Unicode",
      davRoot: server.appendingPathComponent("dav/spaces/" + composed), rootItemID: "root")
    let sibling = report([row("/dav/spaces/e%CC%81/Plan.txt")], range: "*/1")
    XCTAssertThrowsError(
      try FavoriteInventoryParser.parse(
        sibling, account: account, spaces: [unicodeSpace], endpoint: endpoint)
    ) {
      XCTAssertEqual($0 as? FavoriteInventoryError, .unsupportedLocation)
    }
    let exact = report([row("/dav/spaces/%C3%A9/Plan.txt")], range: "*/1")
    let admitted = try FavoriteInventoryParser.parse(
      exact, account: account, spaces: [unicodeSpace], endpoint: endpoint)
    XCTAssertEqual(admitted.locators.count, 1)
    let spaces = [
      CloudSpace(id: composed, name: "One", davRoot: space.davRoot, rootItemID: "one"),
      CloudSpace(id: decomposed, name: "Two", davRoot: unicodeSpace.davRoot, rootItemID: "two"),
    ]
    XCTAssertNoThrow(
      try SearchReportParser.validateSpaces(spaces, policy: EndpointPolicy(server: server)))
  }

  func testSearchParserAlsoKeepsByteExactOwnershipAndDuplicateKeys() throws {
    func searchRow(_ href: String, id: String) -> String {
      row(href, id: id)
        .replacingOccurrences(of: "</d:prop>", with: "<d:resourcetype/></d:prop>")
        .replacingOccurrences(
          of: "</d:response>",
          with: """
            <d:propstat><d:prop><d:getcontenttype/><v:integrity-id xmlns:v="ocrclone"/></d:prop>
            <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
            """)
    }
    let response = report(
      [
        searchRow("/dav/spaces/storage/one", id: "\u{E9}"),
        searchRow("/dav/spaces/storage/two", id: "e\u{301}"),
      ], range: nil)
    let page = try SearchReportParser.parse(
      response.body, account: account, spaces: [space], endpoint: endpoint, pattern: "test")
    XCTAssertEqual(page.locators.count, 2)
    let unicodeSpace = CloudSpace(
      id: "unicode", name: "Unicode", davRoot: server.appendingPathComponent("dav/spaces/\u{E9}"),
      rootItemID: "root")
    let wrong = report([searchRow("/dav/spaces/e%CC%81/Plan.txt", id: "target")], range: nil)
    XCTAssertThrowsError(
      try SearchReportParser.parse(
        wrong.body, account: account, spaces: [unicodeSpace], endpoint: endpoint, pattern: "test"))
  }

  func testUnsafeForeignSiblingTraversalAndEncodedSeparatorPathsAreRejected() throws {
    for href in [
      "https://foreign.example.test/dav/spaces/storage/Plan.txt",
      "/dav/spaces/storage-other/Plan.txt",
      "/dav/spaces/storage/../Plan.txt", "/dav/spaces/storage/%252e%252e/Plan.txt",
      "/dav/spaces/storage/A%2FB", "/dav/spaces/storage/A%5CB",
      "/dav/spaces/storage/Plan.txt?query=1",
      "/other/dav/spaces/storage/Plan.txt", "/dav/spaces/storage/Plan.txt#fragment",
    ] {
      XCTAssertThrowsError(try parse(report([row(href)], range: "items 0-0/1")))
    }
  }

  func testDuplicatesMissingFailedAndAmbiguousIDsRejectTheWholeInventory() throws {
    let valid = row()
    let failed = valid.replacingOccurrences(of: "200 OK", with: "403 Forbidden")
    let invalid = [
      [valid, valid], [valid, row("/dav/spaces/storage/Other.txt")],
      [valid, failed], [row(id: " ")],
      [valid.replacingOccurrences(of: "<oc:fileid>target</oc:fileid>", with: "")],
      [valid.replacingOccurrences(of: "</d:prop>", with: "<oc:fileid>target</oc:fileid></d:prop>")],
      [
        valid.replacingOccurrences(
          of: "<oc:fileid>target</oc:fileid>", with: "<d:fileid>target</d:fileid>")
      ],
    ]
    for rows in invalid {
      XCTAssertThrowsError(
        try parse(report(rows, range: "items 0-\(max(rows.count - 1, 0))/\(rows.count)"))
      ) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
  }

  func testUnavailableEncryptedSpaceVaultPathAndSpaceRootAreExplicitUnsupportedFailures() throws {
    for (href, id) in [
      ("/dav/spaces/unknown/Plan.txt", "target"),
      ("/dav/spaces/storage/Secret.vault/Plan.txt", "target"),
      ("/dav/spaces/storage/", "root"),
    ] {
      XCTAssertThrowsError(try parse(report([row(href, id: id)], range: "items 0-0/1"))) {
        XCTAssertEqual($0 as? FavoriteInventoryError, .unsupportedLocation)
      }
    }
    XCTAssertThrowsError(
      try parse(report([row("/dav/spaces/storage/", id: "wrong-root")], range: "*/1"))
    ) {
      XCTAssertEqual($0 as? CloudError, .invalidResponse)
    }
  }

  func testXMLStructureEntitiesInvalidEncodingAndOversizeFailWithoutACompleteSnapshot() throws {
    let invalid = [
      Data("<html/>".utf8),
      Data("<!DOCTYPE x [<!ENTITY secret SYSTEM 'file:///private'>]><x>&secret;</x>".utf8),
      Data("<d:multistatus xmlns:d=\"DAV:\"><unknown/></d:multistatus>".utf8),
      Data([0xFF, 0xFE, 0x00]),
      Data("<d:multistatus xmlns:d=\"DAV:\"><d:response>".utf8),
    ]
    for body in invalid {
      XCTAssertThrowsError(try parse(HTTPResponse(status: 207, body: body))) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
    XCTAssertThrowsError(
      try parse(
        HTTPResponse(
          status: 207, body: Data(repeating: 32, count: FavoriteInventoryParser.maximumBytes + 1)))
    ) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
  }

  func testStreamingEnvelopeWhitespaceAndPerResponseBounds() throws {
    let whitespace = HTTPResponse(
      status: 207,
      body: Data((prefix + String(repeating: "\n ", count: 20_000) + "</d:multistatus>").utf8))
    XCTAssertTrue(try parse(whitespace).locators.isEmpty)
    let extensions = [
      String(repeating: "<oc:unused/>", count: 257),
      String(repeating: "<oc:unused>", count: 17) + String(repeating: "</oc:unused>", count: 17),
      "<oc:unused>" + String(repeating: "x", count: 16_385) + "</oc:unused>",
    ]
    for extra in extensions {
      let expanded = row().replacingOccurrences(of: "</d:prop>", with: extra + "</d:prop>")
      XCTAssertThrowsError(try parse(report([expanded], range: "*/1"))) {
        XCTAssertEqual($0 as? CloudError, .invalidResponse)
      }
    }
  }

  func testAnUnboundAccountCannotRequestOrPublishAnInventory() async throws {
    let unbound = CloudAccount(id: "", server: server, displayName: "Synthetic")
    let transport = InventoryTransport([])
    do {
      _ = try await FavoriteInventoryClient(account: unbound, transport: transport).snapshot(
        credential: credential)
      XCTFail("An empty account identity cannot bind a complete Favorites response.")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidEndpoint)
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
    XCTAssertThrowsError(
      try FavoriteInventoryParser.parse(
        report([], range: nil), account: unbound, spaces: [space], endpoint: endpoint)
    ) {
      XCTAssertEqual($0 as? CloudError, .invalidEndpoint)
    }
  }

  func testOneHundredThousandRowsSucceedWithoutTheCappedSearchNodeLimit() throws {
    var body = prefix
    for index in 0..<100_000 { body += row("/dav/spaces/storage/f\(index)", id: "id\(index)") }
    let complete = body + "</d:multistatus>"
    let result = try parse(
      HTTPResponse(status: 207, body: Data(complete.utf8), contentRange: "items 0-99999/100000"))
    XCTAssertEqual(result.locators.count, 100_000)
    XCTAssertEqual(result.locators.last?.resourceID, "id99999")
    body += row("/dav/spaces/storage/overflow", id: "overflow") + "</d:multistatus>"
    XCTAssertThrowsError(
      try parse(
        HTTPResponse(status: 207, body: Data(body.utf8), contentRange: "items 0-100000/100001"))
    ) {
      XCTAssertEqual($0 as? FavoriteInventoryError, .incompleteResponse)
    }
  }

  func testClientUnsupportedCapabilityEncryptedSpaceAndHTTPFailureDoNotRetry() async throws {
    let unsupported = InventoryTransport([capability(enabled: false)])
    do {
      _ = try await FavoriteInventoryClient(account: account, transport: unsupported).snapshot(
        credential: credential)
      XCTFail("Unsupported search enabled Favorites inventory.")
    } catch {
      XCTAssertEqual(error as? SearchError, .unsupported)
    }
    let onlyCapability = await unsupported.recorded()
    XCTAssertEqual(onlyCapability.count, 1)
    let vault = HTTPResponse(
      status: 200,
      body: Data(
        #"{"value":[{"id":"drive","name":"Encrypted","@libre.graph.contentType":"application/vnd.opencloud.vault"}]}"#
          .utf8))
    let encrypted = InventoryTransport([capability(), vault, report([row()], range: "*/1")])
    do {
      _ = try await FavoriteInventoryClient(account: account, transport: encrypted).snapshot(
        credential: credential)
      XCTFail("An excluded encrypted Space established a Favorites snapshot.")
    } catch {
      XCTAssertEqual(error as? FavoriteInventoryError, .unsupportedLocation)
    }
    for status in [302, 401, 403, 500] {
      let transport = InventoryTransport([
        capability(), discovery(), HTTPResponse(status: status, body: Data()),
      ])
      do {
        _ = try await FavoriteInventoryClient(account: account, transport: transport).snapshot(
          credential: credential)
        XCTFail("HTTP failure returned a Favorites snapshot.")
      } catch {
        XCTAssertEqual(error as? CloudError, .http(status))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 3)
    }
  }

  func testCancellationBeforeAndAfterEveryClientRequestNeverPublishesPartialSnapshot() async throws
  {
    for cancelAt in 0...3 {
      let transport = InventoryTransport(
        [capability(), discovery(), report([row()], range: "*/1")], cancelAt: cancelAt)
      let client = FavoriteInventoryClient(account: account, transport: transport)
      let authorization = credential
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.snapshot(credential: authorization)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled inventory returned a snapshot.")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  private func parse(_ response: HTTPResponse) throws -> FavoriteSnapshot {
    try FavoriteInventoryParser.parse(
      response, account: account, spaces: [space], endpoint: endpoint)
  }

  private func capability(enabled: Bool = true) -> HTTPResponse {
    HTTPResponse(
      status: 200,
      body: Data(
        "{\"ocs\":{\"data\":{\"capabilities\":{\"dav\":{\"reports\":\(enabled ? "[\"search-files\"]" : "[]")}}}}}"
          .utf8))
  }

  private func discovery() -> HTTPResponse {
    HTTPResponse(
      status: 200,
      body: Data(
        "{\"value\":[{\"id\":\"drive\",\"name\":\"Personal\",\"root\":{\"id\":\"root\",\"webDavUrl\":\"\(space.davRoot.absoluteString)\"}}]}"
          .utf8))
  }

  private var prefix: String {
    "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">"
  }

  private func report(_ rows: [String], range: String?) -> HTTPResponse {
    HTTPResponse(
      status: 207, body: Data((prefix + rows.joined() + "</d:multistatus>").utf8),
      contentRange: range)
  }

  private func row(_ href: String = "/dav/spaces/storage/Plan.txt", id: String = "target") -> String
  {
    "<d:response><d:href>\(href)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  }
}
