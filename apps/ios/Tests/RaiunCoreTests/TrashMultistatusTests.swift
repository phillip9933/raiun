import Foundation
import XCTest

@testable import RaiunCore

final class TrashMultistatusTests: XCTestCase {
  func testAndroidOriginalMetadataFixtureAndHrefOnlySelf() throws {
    let rows = try TrashFixtures.parse([
      TrashFixtures.selfRow,
      TrashFixtures.row(
        metadata:
          "<oc:trashbin-delete-datetime>2026-09-08T10:15:30Z</oc:trashbin-delete-datetime><d:getcontentlength>42</d:getcontentlength>",
        path: "Documents/report.pdf"),
    ])
    let entry = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(entry.accountID, TrashFixtures.account.id)
    XCTAssertEqual(entry.spaceID, TrashFixtures.space.id)
    XCTAssertEqual(entry.id, "trash-id")
    XCTAssertEqual(entry.name, "report.pdf")
    XCTAssertEqual(entry.originalPath, "/Documents/report.pdf")
    XCTAssertEqual(entry.deletedAt, ISO8601DateFormatter().date(from: "2026-09-08T10:15:30Z"))
    XCTAssertEqual(entry.size, 42)
    XCTAssertFalse(entry.isFolder)
    XCTAssertEqual(entry.encryption, .unknown)
    XCTAssertEqual(try TrashFixtures.parse([TrashFixtures.row()]).count, 1)
    XCTAssertTrue(try TrashFixtures.parse([TrashFixtures.selfRow]).isEmpty)
    XCTAssertThrowsError(try TrashFixtures.parse([TrashFixtures.selfRow, TrashFixtures.selfRow]))
  }

  func testRevaMissingVaultPropertyInTrashKeepsUnknownEvidence() throws {
    let endpoint = try TrashEndpoint(account: TrashFixtures.account, space: TrashFixtures.space)
    // The Spaces trash handler uses the requested namespace as a literal
    // prefix for unsupported properties, with only d, s and oc declared.
    let header = """
      <?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:" \
      xmlns:s="http://sabredav.org/ns" xmlns:oc="http://owncloud.org/ns">
      """
    let missing = """
      <d:propstat><d:prop><d:getcontenttype></d:getcontenttype>\
      <ocrclone:integrity-id></ocrclone:integrity-id></d:prop>\
      <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
      """
    let row = TrashFixtures.row(path: "Documents/report.pdf").replacingOccurrences(
      of: "</d:response>", with: missing + "</d:response>")
    let original = header + row + "</d:multistatus>"
    let result = try TrashMultistatus.parse(Data(original.utf8), endpoint: endpoint)
    XCTAssertEqual(result.first?.encryption, .unknown)
    XCTAssertEqual(result.first?.name, "report.pdf")
    for invalid in [
      original + "<extra/>",
      original.replacingOccurrences(of: "404 Not Found", with: "200 OK"),
      original.replacingOccurrences(of: "</ocrclone:", with: "token</ocrclone:"),
      original.replacingOccurrences(of: "ocrclone:", with: "unrecognized:"),
    ] {
      XCTAssertThrowsError(try TrashMultistatus.parse(Data(invalid.utf8), endpoint: endpoint))
    }
  }

  func testFileAndFolderSizePrecedenceAndUnknownMetadata() throws {
    let rows = try TrashFixtures.parse([
      TrashFixtures.row(
        TrashFixtures.bin + "/file",
        metadata: "<d:getcontentlength>7</d:getcontentlength><oc:size>90</oc:size>"),
      TrashFixtures.row(
        TrashFixtures.bin + "/folder", folder: true,
        metadata: "<d:getcontentlength>0</d:getcontentlength><oc:size>90</oc:size>"),
      TrashFixtures.row(TrashFixtures.bin + "/fallback", metadata: "<oc:size>8</oc:size>"),
      TrashFixtures.row(
        TrashFixtures.bin + "/unknown", folder: true,
        metadata:
          "<d:getcontentlength>0</d:getcontentlength><oc:trashbin-delete-datetime>bad-date</oc:trashbin-delete-datetime>",
        name: nil, path: nil),
      TrashFixtures.row(
        TrashFixtures.bin + "/negative", metadata: "<d:getcontentlength>-1</d:getcontentlength>"),
      TrashFixtures.row(
        TrashFixtures.bin + "/overflow",
        metadata: "<d:getcontentlength>9223372036854775808</d:getcontentlength>"),
    ])
    XCTAssertEqual(rows.map(\.size), [7, 90, 8, nil, nil, nil])
    XCTAssertEqual(rows[3].name, "unknown")
    XCTAssertNil(rows[3].originalPath)
    XCTAssertNil(rows[3].deletedAt)
    XCTAssertTrue(rows[3].isFolder)
    XCTAssertTrue(rows.allSatisfy({ $0.encryption == .unknown }))
  }

  func testTaggedOpenCloudUTCTimestampAndExistingISO8601Formats() throws {
    let timestamps = [
      "Tue, 08 Sep 2026 10:15:30 +0000",
      "2026-09-08T10:15:30Z",
      "2026-09-08T10:15:30.500Z",
    ]
    let rows = try TrashFixtures.parse(
      timestamps.enumerated().map { index, value in
        TrashFixtures.row(
          TrashFixtures.bin + "/date-\(index)",
          metadata: "<oc:trashbin-delete-datetime>\(value)</oc:trashbin-delete-datetime>")
      })
    let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-08T10:15:30Z"))
    XCTAssertEqual(rows.map(\.deletedAt), [expected, expected, expected.addingTimeInterval(0.5)])
  }

  func testMissingAndNoncanonicalOpenCloudTimestampsRemainUnknown() throws {
    let timestamps = [
      "Mon, 08 Sep 2026 10:15:30 +0000",
      "Tue, 8 Sep 2026 10:15:30 +0000",
      "Thu, 31 Sep 2026 10:15:30 +0000",
      "Tue, 08 Sep 2026 10:15:30 +0100",
      "Tue, 08 Sep 2026 10:15:30 +0000 trailing",
      "",
    ]
    let rows = try TrashFixtures.parse(
      [TrashFixtures.row()]
        + timestamps.enumerated().map { index, value in
          TrashFixtures.row(
            TrashFixtures.bin + "/date-\(index)",
            metadata: "<oc:trashbin-delete-datetime>\(value)</oc:trashbin-delete-datetime>")
        })
    XCTAssertEqual(rows.count, timestamps.count + 1)
    XCTAssertTrue(rows.allSatisfy { $0.deletedAt == nil })
  }

  func testInvalidFileLengthFallsBackToIndependentlyParsedAggregateSize() throws {
    for invalid in ["bad-size", "-1", "9223372036854775808"] {
      let rows = try TrashFixtures.parse([
        TrashFixtures.row(
          TrashFixtures.bin + "/fallback",
          metadata: "<d:getcontentlength>\(invalid)</d:getcontentlength><oc:size>42</oc:size>"),
        TrashFixtures.row(
          TrashFixtures.bin + "/unknown",
          metadata: "<d:getcontentlength>\(invalid)</d:getcontentlength><oc:size>bad-size</oc:size>"
        ),
      ])
      XCTAssertEqual(rows[0].size, 42, invalid)
      XCTAssertNil(rows[1].size, invalid)
    }
    let folder = try TrashFixtures.parse([
      TrashFixtures.row(
        folder: true, metadata: "<d:getcontentlength>7</d:getcontentlength><oc:size>-1</oc:size>")
    ])
    XCTAssertNil(folder.first?.size)
  }

  func testOnlyPositiveEncryptionMarkersClassifyEncryptedAndNeverAssumeOrdinary() throws {
    let rows = try TrashFixtures.parse([
      TrashFixtures.row(TrashFixtures.bin + "/name", name: "Secret.VAULT"),
      TrashFixtures.row(TrashFixtures.bin + "/path", path: "/Secret.vault/file"),
      TrashFixtures.row(
        TrashFixtures.bin + "/mime",
        metadata: "<d:getcontenttype>APPLICATION/VND.OPENCLOUD.VAULT</d:getcontenttype>"),
      TrashFixtures.row(
        TrashFixtures.bin + "/marker", metadata: "<v:integrity-id>opaque</v:integrity-id>"),
      TrashFixtures.row(TrashFixtures.bin + "/absent", metadata: "<v:integrity-id/>"),
    ])
    XCTAssertEqual(
      rows.map(\.encryption), [.encrypted, .encrypted, .encrypted, .encrypted, .unknown])
  }

  func testUnicodeByteDistinctIDsAndDisplayWhitespaceArePreserved() throws {
    let rows = try TrashFixtures.parse([
      TrashFixtures.row(
        TrashFixtures.bin + "/caf%C3%A9", name: " café .txt ", path: "/ 日本語 / café .txt "),
      TrashFixtures.row(TrashFixtures.bin + "/cafe%CC%81", name: "cafe\u{301}.txt"),
    ])
    XCTAssertEqual(rows.count, 2)
    XCTAssertNotEqual(Data(rows[0].id.utf8), Data(rows[1].id.utf8))
    XCTAssertEqual(rows[0].name, " café .txt ")
    XCTAssertEqual(rows[0].originalPath, "/ 日本語 / café .txt ")
    XCTAssertEqual(
      try TrashFixtures.parse([TrashFixtures.row("relative-id")]).first?.id, "relative-id")
  }

  func testLegalXMLTextAndNamespaceAliasesRetainUnicodeMetadata() throws {
    let endpoint = try TrashEndpoint(account: TrashFixtures.account, space: TrashFixtures.space)
    let xml = String(
      data: TrashFixtures.document([
        TrashFixtures.row(name: "日本語 &amp; draft.txt", path: "/日本語 &amp; draft.txt")
      ]), encoding: .utf8)!
      .replacingOccurrences(of: "<d:", with: "<dav:")
      .replacingOccurrences(of: "</d:", with: "</dav:")
      .replacingOccurrences(of: "xmlns:d=", with: "xmlns:dav=")
    let entries = try TrashMultistatus.parse(Data(xml.utf8), endpoint: endpoint)
    XCTAssertEqual(entries.first?.name, "日本語 & draft.txt")
    XCTAssertEqual(entries.first?.originalPath, "/日本語 & draft.txt")
  }

  func testUntrustedHrefCannotEscapeImmediateScopedBin() throws {
    let bin = TrashFixtures.bin
    for href in [
      "https://foreign.example.test" + bin + "/id", "http://cloud.example.test" + bin + "/id",
      "https://user@cloud.example.test" + bin + "/id", "//foreign.example.test" + bin + "/id",
      bin + "-other/id", "/dav/spaces/trash-bin/storage-id/id",
      "/install/dav/spaces/trash-bin/other/id", bin + "/nested/id",
      bin + "/../storage-id/id", "../storage-id/id", bin + "//id",
      bin + "/%2fid", bin + "/%252fid", bin + "/%255cid", bin + "/%252e%252e",
      bin + "/id?download=1", bin + "/id#fragment", bin + "/id?", bin + "/id#",
    ] { XCTAssertThrowsError(try TrashFixtures.parse([TrashFixtures.row(href)]), href) }
    XCTAssertThrowsError(
      try TrashFixtures.parse([
        TrashFixtures.row(bin + "/id"), TrashFixtures.row(bin + "/%69d"),
      ]))
  }

  func testFailedDuplicateMissingAndMalformedPropertiesRejectWholeInventory() throws {
    let valid = TrashFixtures.row()
    let failed =
      "<d:propstat><d:prop><oc:size/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>"
    let optionalAbsent = valid.replacingOccurrences(
      of: "</d:response>", with: failed + "</d:response>")
    XCTAssertEqual(try TrashFixtures.parse([optionalAbsent]).count, 1)
    for malformed in [
      valid.replacingOccurrences(of: "200 OK", with: "403 Forbidden"),
      valid.replacingOccurrences(of: "200 OK", with: "404 Not Found"),
      valid.replacingOccurrences(of: "200 OK", with: "+200 OK"),
      valid.replacingOccurrences(of: "200 OK", with: "0200 OK"),
      valid.replacingOccurrences(of: "200 OK", with: "２００ OK"),
      valid.replacingOccurrences(of: "<d:status>HTTP/1.1 200 OK</d:status>", with: ""),
      valid.replacingOccurrences(of: "<d:resourcetype></d:resourcetype>", with: ""),
      valid.replacingOccurrences(
        of: "<d:resourcetype></d:resourcetype>",
        with: "<d:resourcetype><d:collection/><d:collection/></d:resourcetype>"),
      valid.replacingOccurrences(
        of: "</d:prop>",
        with: "<oc:trashbin-original-filename>other</oc:trashbin-original-filename></d:prop>"),
      valid.replacingOccurrences(
        of: "report.pdf</oc:trashbin-original-filename>",
        with: "<oc:nested/></oc:trashbin-original-filename>"),
      optionalAbsent.replacingOccurrences(of: "<oc:size/>", with: "<oc:size>40</oc:size>"),
      optionalAbsent.replacingOccurrences(of: "</d:response>", with: failed + "</d:response>"),
      valid.replacingOccurrences(
        of: "</d:response>", with: "<d:status>HTTP/1.1 404 Not Found</d:status></d:response>"),
    ] { XCTAssertThrowsError(try TrashFixtures.parse([malformed])) }
    XCTAssertThrowsError(
      try TrashFixtures.parse([
        valid,
        TrashFixtures.row(TrashFixtures.bin + "/second").replacingOccurrences(
          of: "200 OK", with: "500 Failed"),
      ]))
  }

  func testUntrustedNamesPathsAndScalarLimitsAreRejected() throws {
    for name in ["..", "/file", "a\\b", "a%252fb", String(repeating: "é", count: 2_049)] {
      XCTAssertThrowsError(try TrashFixtures.parse([TrashFixtures.row(name: name)]))
    }
    for path in ["/Documents/../file", "/Documents//file", "/%252e%252e/file", "/a\\b/file"] {
      XCTAssertThrowsError(try TrashFixtures.parse([TrashFixtures.row(path: path)]))
    }
    XCTAssertNil(try TrashFixtures.parse([TrashFixtures.row(path: "/")]).first?.originalPath)
  }

  func testXMLDocumentEntityEncodingAndResourceBoundsAreEnforced() throws {
    let endpoint = try TrashEndpoint(account: TrashFixtures.account, space: TrashFixtures.space)
    let valid = String(data: TrashFixtures.document([TrashFixtures.row()]), encoding: .utf8)!
    let malformed = [
      "<!DOCTYPE d:multistatus [<!ENTITY e 'secret'>]>" + valid,
      "<!DOCTYPE d:multistatus SYSTEM 'https://foreign.example.test/entity'>" + valid,
      "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>" + valid,
      valid.replacingOccurrences(of: "report.pdf", with: "&unknown;"),
      valid + "<extra/>", valid + "\u{0}",
      "<d:multistatus xmlns:d=\"DAV:\">" + String(repeating: "<d:x>", count: 17)
        + String(repeating: "</d:x>", count: 17) + "</d:multistatus>",
      valid.replacingOccurrences(of: "report.pdf", with: String(repeating: "x", count: 16_385)),
      "<d:multistatus xmlns:d=\"DAV:\">" + String(repeating: "<d:x/>", count: 8_192)
        + "</d:multistatus>",
    ]
    for xml in malformed {
      XCTAssertThrowsError(try TrashMultistatus.parse(Data(xml.utf8), endpoint: endpoint))
    }
    XCTAssertThrowsError(
      try TrashMultistatus.parse(
        Data(valid.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }), endpoint: endpoint))
    XCTAssertThrowsError(
      try TrashMultistatus.parse(
        Data(repeating: 0x20, count: TrashMultistatus.maximumBytes + 1), endpoint: endpoint))
    let rows = (0...TrashMultistatus.maximumEntries).map {
      TrashFixtures.row(TrashFixtures.bin + "/id-\($0)", name: nil, path: nil)
    }
    XCTAssertThrowsError(try TrashFixtures.parse(rows)) { error in
      XCTAssertEqual(error as? TrashInventoryError, .listingTooLarge)
    }
    let declared = Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>" + valid).utf8)
    XCTAssertEqual(try TrashMultistatus.parse(declared, endpoint: endpoint).count, 1)
  }
}
