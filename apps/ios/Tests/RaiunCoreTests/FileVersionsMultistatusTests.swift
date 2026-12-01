import Foundation
import XCTest

@testable import RaiunCore

final class FileVersionsMultistatusTests: XCTestCase {
  func testMetadataParentSuccessFilteringUnknownValuesAndNewestFirst() throws {
    let base = FileVersionsFixtures.collection
    let rows = try FileVersionsFixtures.parse([
      FileVersionsFixtures.row(base.absoluteString, collection: true),
      FileVersionsFixtures.row(base.deletingLastPathComponent().absoluteString, collection: true),
      FileVersionsFixtures.row("old", date: "Wed, 01 Oct 2025 12:00:00 GMT", size: "12"),
      FileVersionsFixtures.row("new", date: "Thu, 02 Oct 2025 12:00:00 GMT", size: "0"),
      FileVersionsFixtures.row("unknown", date: "not a date", size: "-1"),
      FileVersionsFixtures.row("denied", size: "100", status: "403 Forbidden"),
    ])
    XCTAssertEqual(rows.map(\.id), ["new", "old", "unknown"])
    XCTAssertEqual(rows[0].modifiedAt, Date(timeIntervalSince1970: 1_759_406_400))
    XCTAssertEqual(rows[0].size, 0)
    XCTAssertEqual(rows[1].size, 12)
    XCTAssertNil(rows[2].modifiedAt)
    XCTAssertNil(rows[2].size)
    XCTAssertTrue(try FileVersionsFixtures.parse([]).isEmpty)
  }

  func testPropertiesAreNamespaceAwareAndOnlySuccessfulValuesAreUsed() throws {
    let row = FileVersionsFixtures.row("A&B", size: "0")
      .replacingOccurrences(
        of: "</d:response>",
        with:
          "<d:propstat><d:prop><d:getlastmodified/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
      )
    let data = SearchFixtures.document([row])
    let alternate = String(decoding: data, as: UTF8.self).replacingOccurrences(
      of: "d:", with: "dav:"
    )
    .replacingOccurrences(of: "xmlns:d=", with: "xmlns:dav=")
    let values = try parse(Data(alternate.utf8))
    XCTAssertEqual(values.first?.id, "A&B")
    XCTAssertEqual(values.first?.size, 0)
    XCTAssertNil(values.first?.modifiedAt)
  }

  func testForeignWrongFileNestedTraversalAndCredentialHrefsAreRejected() throws {
    let base = FileVersionsFixtures.collection.absoluteString
    let bad = [
      "https://foreign.example.test/install/dav/meta/other/v/old",
      "https://user@cloud.example.test/install/dav/meta/other/v/old",
      "/install/dav/meta/other/v/old", "/dav/meta/other/v/old", "nested/old", "..", "a%2Fb",
      "a%252Fb", "a%5Cb", "%2e%2e", base + "old?token=synthetic", base + "old#fragment",
      "//foreign.example.test/version",
      "https://cloud.example.test:444/install/dav/meta/other/v/old",
    ]
    for href in bad {
      XCTAssertThrowsError(try FileVersionsFixtures.parse([FileVersionsFixtures.row(href)]), href)
    }
  }

  func testByteDistinctUnicodeKeysSurviveAndDuplicateDecodedPathsFail() throws {
    let values = try FileVersionsFixtures.parse([
      FileVersionsFixtures.row("caf%C3%A9"), FileVersionsFixtures.row("cafe%CC%81"),
    ])
    XCTAssertEqual(values.count, 2)
    XCTAssertEqual(Set(values.map { Data($0.id.utf8) }).count, 2)
    for rows in [
      [FileVersionsFixtures.row("same"), FileVersionsFixtures.row("same")],
      [FileVersionsFixtures.row("r1"), FileVersionsFixtures.row("r%31")],
    ] { XCTAssertThrowsError(try FileVersionsFixtures.parse(rows)) }
  }

  func testMalformedSchemaAndNonASCIIOrExtendedStatusCodesDoNotBecomeSuccess() throws {
    let good = FileVersionsFixtures.row("old")
    let malformed = [
      "<d:response/>",
      good.replacingOccurrences(of: "</d:href>", with: "</d:href><d:href>other</d:href>"),
      good.replacingOccurrences(
        of: "<d:resourcetype></d:resourcetype>", with: "<d:resourcetype><d:other/></d:resourcetype>"
      ),
      good.replacingOccurrences(of: "</d:prop>", with: "<d:resourcetype/></d:prop>"),
      good.replacingOccurrences(of: "HTTP/1.1 200 OK", with: "HTTP/1.1 0200 OK"),
      good.replacingOccurrences(of: "HTTP/1.1 200 OK", with: "HTTP/1.1 200x OK"),
      good.replacingOccurrences(of: "HTTP/1.1 200 OK", with: "HTTP/1.1 ٢00 OK"),
      good.replacingOccurrences(of: "HTTP/1.1 200 OK", with: "200"),
    ]
    for row in malformed { XCTAssertThrowsError(try FileVersionsFixtures.parse([row])) }
    for document in [
      "<multistatus/>", "<d:multistatus xmlns:d='foreign'/>",
      "<d:multistatus xmlns:d='DAV:'><d:other/></d:multistatus>",
    ] {
      XCTAssertThrowsError(try parse(Data(document.utf8)))
    }
  }

  func testUnsafeXMLAlternateEncodingsAndTruncationAreRejected() throws {
    let valid = String(
      decoding: SearchFixtures.document([FileVersionsFixtures.row("old")]), as: UTF8.self)
    let declarations = [
      "<!DOCTYPE d:multistatus>",
      "<!DOCTYPE d:multistatus [<!ENTITY unused SYSTEM 'file:///synthetic-secret'>]>",
      "<!DOCTYPE d:multistatus [<!ENTITY unused 'expanded'>]>",
    ]
    for declaration in declarations {
      XCTAssertThrowsError(try parse(Data((declaration + valid).utf8)))
    }
    for text in ["<x>\u{0000}</x>", "<x>", "<x>&unknown;</x>"] {
      XCTAssertThrowsError(try parse(Data(text.utf8)))
    }
    let utf16 = "<?xml version='1.0' encoding='UTF-16'?>" + valid
    XCTAssertThrowsError(try parse(Data(utf16.utf8)))
    XCTAssertThrowsError(try parse(utf16.data(using: .utf16)!))
    let latin = "<?xml version='1.0' encoding='ISO-8859-1'?>" + valid
    XCTAssertThrowsError(try parse(latin.data(using: .isoLatin1)!))
  }

  func testAndroidByteAndResponseCeilingsAreKeptWithoutSilentTruncation() throws {
    let accepted = (0..<10_001).map { FileVersionsFixtures.row("r" + String($0)) }
    let pretty = String(decoding: SearchFixtures.document(accepted), as: UTF8.self)
      .replacingOccurrences(of: "</d:response><d:response>", with: "</d:response>\n  <d:response>")
    let document = Data(pretty.utf8)
    XCTAssertLessThan(document.count, 2_000_000)
    XCTAssertEqual(try parse(document).count, 10_001)
    XCTAssertThrowsError(
      try FileVersionsFixtures.parse(accepted + [FileVersionsFixtures.row("one-more")])
    ) {
      XCTAssertEqual($0 as? FileVersionsError, .listingTooLarge)
    }
    let empty = SearchFixtures.document([])
    let exact = empty + Data(repeating: 32, count: 2_000_000 - empty.count)
    XCTAssertTrue(try parse(exact).isEmpty)
    XCTAssertThrowsError(try parse(exact + Data([32]))) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
  }

  func testFeatureLocalNodeDepthAndTextCapsRefuseUnboundedMetadata() throws {
    let manyProperties = (0..<100_000).map { "<d:p" + String($0) + "/>" }.joined()
    let expanded = FileVersionsFixtures.row("old", extra: manyProperties)
    XCTAssertLessThan(SearchFixtures.document([expanded]).count, 2_000_000)
    XCTAssertThrowsError(try FileVersionsFixtures.parse([expanded]))
    let tooLong = FileVersionsFixtures.row("old", date: String(repeating: "x", count: 16_385))
    XCTAssertThrowsError(try FileVersionsFixtures.parse([tooLong]))
    let deep = "<x>" + String(repeating: "<x>", count: 100) + String(repeating: "</x>", count: 101)
    XCTAssertThrowsError(try parse(Data(deep.utf8)))
  }

  private func parse(_ data: Data) throws -> [RemoteFileVersion] {
    try FileVersionsMultistatus.parse(
      data,
      endpoint: FileVersionsEndpoint(
        account: FileVersionsFixtures.account, item: FileVersionsFixtures.item(),
        space: FileVersionsFixtures.space))
  }
}
