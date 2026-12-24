import Foundation
import XCTest

@testable import RaiunCore

final class SearchReportParserTests: XCTestCase {
  func testAliasesPlusSignsAlternateIDsAndMultipleSpacesRetainOwningAccount() throws {
    let alternate = row("/remote.php/dav/spaces/storage-id/Test%20+%20test/a.txt", id: "alternate")
      .replacingOccurrences(of: "oc:fileid", with: "oc:id")
    let shared = row("/dav/spaces/shared-storage/folder", id: "shared-id", folder: true)
    let page = try parse(
      [alternate, shared], spaces: [SearchFixtures.space, SearchFixtures.otherSpace])
    XCTAssertEqual(page.locators.map(\.resourceID), ["alternate", "shared-id"])
    XCTAssertEqual(page.locators[0].url.path, "/dav/spaces/storage-id/Test + test/a.txt")
    XCTAssertEqual(page.locators[0].space.id, "drive-id")
    XCTAssertEqual(page.locators[1].space.id, "shared-drive")
    XCTAssertEqual(page.locators[1].isFolder, true)
    XCTAssertTrue(page.locators.allSatisfy({ $0.accountID == SearchFixtures.account.id }))
    XCTAssertFalse(page.isCapped)
    let both = row("/dav/spaces/storage-id/file", id: "preferred")
      .replacingOccurrences(of: "</d:prop>", with: "<oc:id>different-alternate</oc:id></d:prop>")
    XCTAssertEqual(try parse([both]).locators.first?.resourceID, "preferred")
  }

  func testRawResultCountControlsCappedStateBeforeEncryptedFiltering() throws {
    let rows = (0..<51).map { index in
      row(
        "/dav/spaces/storage-id/file-\(index)", id: "id-\(index)",
        integrity: index == 0 ? "encrypted" : "")
    }
    let page = try parse(rows)
    XCTAssertTrue(page.isCapped)
    XCTAssertEqual(page.locators.count, 50)
    XCTAssertEqual(page.locators.first?.resourceID, "id-1")
    let excluded = try parse(
      rows.map {
        $0.replacingOccurrences(
          of: "<v:integrity-id/>", with: "<v:integrity-id>secret</v:integrity-id>")
      })
    XCTAssertTrue(excluded.isCapped)
    XCTAssertTrue(excluded.locators.isEmpty)
    XCTAssertEqual(try parse(Array(rows.prefix(50))).isCapped, false)
    XCTAssertEqual(try parse([]).locators.count, 0)
    XCTAssertThrowsError(try parse(rows + [row("/dav/spaces/storage-id/extra", id: "extra")]))
  }

  func testPreservesReportedTypeSizeAndDateWithoutChangingLocatorIdentity() throws {
    let date = "<d:getlastmodified>Sat, 12 Dec 2026 01:02:03 GMT</d:getlastmodified>"
    let image = row("/dav/spaces/storage-id/photo", id: "image", mime: "IMAGE/PNG; quality=high")
    let enriched = image.replacingOccurrences(
      of: "</d:prop>", with: "<d:getcontentlength>1000000</d:getcontentlength>\(date)</d:prop>")
    let folder = row(
      "/dav/spaces/storage-id/folder", id: "folder", folder: true, mime: "image/png"
    ).replacingOccurrences(
      of: "</d:prop>", with: "<d:getcontentlength>42</d:getcontentlength>\(date)</d:prop>")
    let page = try parse([enriched, folder])
    let imageLocator = try XCTUnwrap(page.locators.first)
    let folderLocator = try XCTUnwrap(page.locators.last)

    XCTAssertEqual(imageLocator.listedFileType, .image)
    XCTAssertEqual(imageLocator.size, 1_000_000)
    XCTAssertEqual(
      imageLocator.modifiedAt, try Date.ISO8601FormatStyle().parse("2026-12-12T01:02:03Z"))
    XCTAssertNil(folderLocator.listedFileType)
    XCTAssertNil(folderLocator.size)
    XCTAssertEqual(folderLocator.modifiedAt, imageLocator.modifiedAt)
    let originalLocator = try XCTUnwrap(try parse([image]).locators.first)
    XCTAssertEqual(Set([imageLocator, originalLocator]).count, 1)
  }

  func testUnusablePresentationHintsDoNotBecomeFilterMetadataOrRemoveResults() throws {
    let missing = row("/dav/spaces/storage-id/missing", id: "missing", mime: "image/")
    let invalid = row(
      "/dav/spaces/storage-id/invalid", id: "invalid", mime: "application/pdf-other"
    ).replacingOccurrences(
      of: "</d:prop>",
      with:
        "<d:getcontentlength>9223372036854775808</d:getcontentlength><d:getlastmodified>\(String(repeating: "x", count: 65))</d:getlastmodified></d:prop>"
    )
    let absent = row("/dav/spaces/storage-id/absent", id: "absent").replacingOccurrences(
      of: "</d:response>",
      with:
        "<d:propstat><d:prop><d:getcontentlength/><d:getlastmodified/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
    )
    let page = try parse([missing, invalid, absent])

    XCTAssertEqual(page.locators.map(\.resourceID), ["missing", "invalid", "absent"])
    for locator in page.locators {
      XCTAssertNil(locator.listedFileType)
      XCTAssertNil(locator.size)
      XCTAssertNil(locator.modifiedAt)
    }
  }

  func testAllEncryptedMarkersAreExcludedAfterOriginAndOwnershipValidation() throws {
    let rows = [
      row("/dav/spaces/storage-id/Secret.VAULT/file", id: "path"),
      row("/dav/spaces/storage-id/file", id: "mime", mime: "APPLICATION/VND.OPENCLOUD.VAULT"),
      row("/dav/spaces/storage-id/opaque", id: "integrity", integrity: "nonempty"),
      row("/dav/spaces/storage-id/name", id: "name", name: "Secret.vault"),
      row("/dav/spaces/storage-id/ordinary", id: "ordinary"),
    ]
    XCTAssertEqual(try parse(rows).locators.map(\.resourceID), ["ordinary"])
    XCTAssertThrowsError(
      try parse([
        row("https://foreign.example.test/dav/spaces/storage-id/Secret.vault", id: "foreign")
      ]))
    XCTAssertThrowsError(try parse([row("/dav/spaces/not-owned/Secret.vault", id: "unknown")]))
  }

  func testUnsafeHrefSyntaxOriginsAndSiblingPrefixesAreRejected() throws {
    let hrefs = [
      "https://foreign.example.test/dav/spaces/storage-id/file",
      "http://cloud.example.test/dav/spaces/storage-id/file",
      "https://user@cloud.example.test/dav/spaces/storage-id/file",
      "//foreign.example.test/dav/spaces/storage-id/file",
      "/dav/spaces/storage-id-other/file", "/dav/spaces/unknown/file",
      "/dav/spaces/storage-id/file?download=1",
      "/dav/spaces/storage-id/file#fragment", "/dav/spaces/storage-id/%2Fsecret",
      "/dav/spaces/storage-id/%252fsecret",
      "/dav/spaces/storage-id/%255csecret", "/dav/spaces/storage-id/%252e%252e/file",
      "/dav/spaces/storage-id/../storage-id/file", "storage-id/../storage-id/file",
      "/dav/spaces/storage-id//file", "/unrelated/remote.php/dav/spaces/storage-id/file",
      "/dav/spaces/storage-id/percent%2500name", "/dav/spaces/storage-id/file?",
      "/dav/spaces/storage-id/file#",
    ]
    for href in hrefs { XCTAssertThrowsError(try parse([row(href, id: "id")]), href) }
    XCTAssertEqual(
      try parse([row("storage-id/relative.txt", id: "relative")]).locators.first?.url.path,
      "/dav/spaces/storage-id/relative.txt")
  }

  func testPartialDuplicateAndMissingPropertyResponsesFailInsteadOfDroppingRows() throws {
    let valid = row("/dav/spaces/storage-id/file", id: "id")
    let mutations = [
      valid.replacingOccurrences(of: "200 OK", with: "403 Forbidden"),
      valid.replacingOccurrences(of: "200 OK", with: "404 Not Found"),
      valid.replacingOccurrences(of: "<d:status>HTTP/1.1 200 OK</d:status>", with: ""),
      valid.replacingOccurrences(of: "<v:integrity-id/>", with: ""),
      valid.replacingOccurrences(of: "<d:getcontenttype>text/plain</d:getcontenttype>", with: ""),
      valid.replacingOccurrences(of: "<oc:fileid>id</oc:fileid>", with: ""),
      valid.replacingOccurrences(of: "<d:resourcetype></d:resourcetype>", with: ""),
      valid.replacingOccurrences(
        of: "<oc:fileid>id</oc:fileid>",
        with: "<oc:fileid>id</oc:fileid><oc:fileid>other</oc:fileid>"),
      valid.replacingOccurrences(
        of: "<d:resourcetype></d:resourcetype>",
        with: "<d:resourcetype><d:collection/><d:collection/></d:resourcetype>"),
      valid.replacingOccurrences(
        of: "<oc:fileid>id</oc:fileid>", with: "<oc:fileid><oc:id>nested</oc:id></oc:fileid>"),
      valid.replacingOccurrences(
        of: "</d:response>", with: "<d:status>HTTP/1.1 404 Not Found</d:status></d:response>"),
      valid.replacingOccurrences(
        of: "<oc:fileid>id</oc:fileid>", with: "<oc:fileid>   </oc:fileid>"),
    ]
    for malformed in mutations { XCTAssertThrowsError(try parse([malformed])) }
    let failedSecond = row("/dav/spaces/storage-id/second", id: "second")
      .replacingOccurrences(of: "200 OK", with: "403 Forbidden")
    XCTAssertThrowsError(try parse([valid, failedSecond]))
    let duplicateMarker = valid.replacingOccurrences(
      of: "</d:response>",
      with:
        "<d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
    )
    XCTAssertThrowsError(try parse([duplicateMarker]))
    let explicitAbsence = valid.replacingOccurrences(of: "<v:integrity-id/>", with: "")
      .replacingOccurrences(
        of: "</d:response>",
        with:
          "<d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
      )
    XCTAssertEqual(try parse([explicitAbsence]).locators.count, 1)
  }

  func testDuplicateCanonicalLocationsAndPerSpaceIDsAreRejected() throws {
    let first = row("/dav/spaces/storage-id/file", id: "id")
    XCTAssertThrowsError(
      try parse([first, row("/remote.php/dav/spaces/storage-id/file", id: "other")]))
    XCTAssertThrowsError(try parse([first, row("/dav/spaces/storage-id/other", id: "id")]))
    XCTAssertThrowsError(try parse([first, row("/dav/spaces/storage-id/%66ile", id: "other")]))
    XCTAssertThrowsError(try parse([row("/dav/spaces/storage-id", id: "wrong-root")]))
    XCTAssertEqual(
      try parse([row("/dav/spaces/storage-id", id: "root-id", folder: true)]).locators.count, 0)
    XCTAssertThrowsError(try parse([row("/dav/spaces/storage-id", id: "root-id", folder: false)]))
    XCTAssertEqual(
      try parse(
        [first, row("/dav/spaces/shared-storage/file", id: "id")],
        spaces: [SearchFixtures.space, SearchFixtures.otherSpace]
      ).locators.count, 2)
  }

  func testDocumentDeclarationCommentsAndSurroundingWhitespacePreserveResults() throws {
    let xml = envelope([row("/dav/spaces/storage-id/file", id: "id")])
    for wrapped in [
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!--before-->\n" + xml + "\n<!--after-->\n",
      "  \n\t<!--before-->" + xml + "<!--after--> \n",
    ] {
      XCTAssertEqual(try parseData(Data(wrapped.utf8)).locators.first?.resourceID, "id")
    }
    XCTAssertThrowsError(try parseData(Data(("unexpected" + xml).utf8)))
    XCTAssertThrowsError(try parseData(Data((xml + "unexpected").utf8)))
    XCTAssertThrowsError(try parseData(Data((xml + "<extra/>").utf8)))
    XCTAssertNoThrow(try parseData(Data((xml + "  \n<!-- complete -->").utf8)))
  }

  func testXMLSecurityGeometryAndResourceBounds() throws {
    let xml = envelope([row("/dav/spaces/storage-id/file", id: "id")])
    let invalid = [
      "<!DOCTYPE d:multistatus [<!ENTITY injected 'data'>]>" + xml,
      "<!DOCTYPE d:multistatus SYSTEM 'https://foreign.example.test/entity'>" + xml,
      xml.replacingOccurrences(of: "DAV:", with: "urn:not-dav"),
      xml.replacingOccurrences(of: "<d:multistatus", with: "<d:not-multistatus")
        .replacingOccurrences(of: "</d:multistatus>", with: "</d:not-multistatus>"),
      String(xml.dropLast(8)),
      envelope(["<d:wrapper>" + row("/dav/spaces/storage-id/file", id: "id") + "</d:wrapper>"]),
      envelope([
        String(repeating: "<d:wrapper>", count: 17) + String(repeating: "</d:wrapper>", count: 17)
      ]),
      envelope([String(repeating: "<d:node/>", count: 8_193)]),
      xml.replacingOccurrences(
        of: "<oc:fileid>id</oc:fileid>",
        with:
          "<oc:fileid>" + String(repeating: "x", count: 16_385) + "</oc:fileid>"),
      xml.replacingOccurrences(
        of: "<oc:fileid>id</oc:fileid>", with: "<oc:fileid>id&#xA;bad</oc:fileid>"),
    ]
    for value in invalid { XCTAssertThrowsError(try parseData(Data(value.utf8))) }
    XCTAssertThrowsError(try parseData(try XCTUnwrap(xml.data(using: .utf16))))
    XCTAssertThrowsError(
      try parseData(Data(repeating: 0x20, count: SearchReportParser.maximumBytes + 1))
    ) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
  }

  func testBasePathAliasNormalizationAndParserCancellation() async throws {
    let account = CloudAccount(
      id: "nested", server: URL(string: "https://cloud.example.test/install")!,
      displayName: "Nested")
    let space = CloudSpace(
      id: "drive", name: "Nested",
      davRoot: account.server.appendingPathComponent("dav/spaces/storage-id"), rootItemID: "root")
    let page = try SearchReportParser.parse(
      Data(envelope([row("/install/remote.php/dav/spaces/storage-id/file", id: "id")]).utf8),
      account: account, spaces: [space],
      endpoint: account.server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true),
      pattern: "file")
    XCTAssertEqual(page.locators.first?.url.path, "/install/dav/spaces/storage-id/file")
    let empty = Data(envelope([]).utf8)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try SearchReportParser.parse(
        empty, account: SearchFixtures.account,
        spaces: [SearchFixtures.space], endpoint: SearchFixtures.endpoint, pattern: "plan")
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled parser returned results")
    } catch is CancellationError {}
  }

  private func parse(_ rows: [String], spaces: [CloudSpace] = [SearchFixtures.space]) throws
    -> SearchPage
  {
    try parseData(Data(envelope(rows).utf8), spaces: spaces)
  }

  private func parseData(_ data: Data, spaces: [CloudSpace] = [SearchFixtures.space]) throws
    -> SearchPage
  {
    try SearchReportParser.parse(
      data, account: SearchFixtures.account, spaces: spaces,
      endpoint: SearchFixtures.endpoint, pattern: "plan")
  }

  private func envelope(_ rows: [String]) -> String {
    "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">"
      + rows.joined() + "</d:multistatus>"
  }

  private func row(
    _ href: String, id: String, folder: Bool = false,
    mime: String = "text/plain", integrity: String = "", name: String? = nil
  ) -> String {
    let nameProperty = name.map { "<oc:name>\($0)</oc:name>" } ?? ""
    let marker =
      integrity.isEmpty ? "<v:integrity-id/>" : "<v:integrity-id>\(integrity)</v:integrity-id>"
    return
      "<d:response><d:href>\(href)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid>\(nameProperty)<d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype><d:getcontenttype>\(mime)</d:getcontenttype>\(marker)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  }
}
