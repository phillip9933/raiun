import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class LocalFileChecksTests: XCTestCase {
  func testDuplicateGroupsRequireEqualBytesAndKeepListingOrder() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = candidate("first.txt", size: 4)
    let different = candidate("different.txt", size: 4)
    let second = candidate("second.txt", size: 4)
    let missing = candidate("missing.txt", size: 4)
    let urls = try [
      first.record.id: write(Data("same".utf8), named: "a", in: root),
      different.record.id: write(Data("else".utf8), named: "b", in: root),
      second.record.id: write(Data("same".utf8), named: "c", in: root),
    ]

    let result = try await LocalFileChecks.run(
      .duplicates, candidates: [first, different, second, missing], urls: urls, isLimited: false
    ) { _ in }

    XCTAssertEqual(result.groups, [[first.item, second.item]])
    XCTAssertEqual(result.skipped, 1)
    XCTAssertFalse(result.isLimited)
  }

  func testTextSupportsBOMCaseFoldingCSVLogAndExplicitMIMEButRefusesBinary() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let markdown = Data([0xef, 0xbb, 0xbf]) + Data("# Raiun\r\n".utf8)
    let text = Data("id,RAIUN\n".utf8)
    let binary = text + Data([0])
    let md = candidate("notes.md", size: Int64(markdown.count))
    let csv = candidate("summary.csv", size: Int64(text.count))
    let log = candidate("native.log", size: Int64(text.count))
    let explicit = candidate("extensionless", size: Int64(text.count), mime: "text/plain")
    let bad = candidate("binary.txt", size: Int64(binary.count))
    let ignored = candidate("download.zip", size: Int64(text.count))
    let urls = try [
      md.record.id: write(markdown, named: "a", in: root),
      csv.record.id: write(text, named: "b", in: root),
      log.record.id: write(text, named: "c", in: root),
      explicit.record.id: write(text, named: "d", in: root),
      bad.record.id: write(binary, named: "e", in: root),
      ignored.record.id: write(text, named: "f", in: root),
    ]

    let result = try await LocalFileChecks.run(
      .text(" raiun "), candidates: [md, csv, log, explicit, bad, ignored], urls: urls,
      isLimited: false
    ) { _ in }

    XCTAssertEqual(result.groups, [[md.item, csv.item, log.item, explicit.item]])
    XCTAssertEqual(result.skipped, 1)
  }

  func testLargeTextMatchesAcrossAUTF8ReadBoundaryButRejectsMalformedTrailingBytes() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    var bytes = Data(repeating: 0x61, count: 5 * 64 * 1_024 - 3)
    bytes.append(contentsOf: "go🌧 now".utf8)
    XCTAssertGreaterThan(bytes.count, TextEditorDocument.maximumBytes)
    let cutOffScalar = bytes + Data([0xf0, 0x9f])
    let admitted = candidate("large.txt", size: Int64(bytes.count))
    let invalid = candidate("truncated.txt", size: Int64(cutOffScalar.count))
    let oversized = candidate("oversized.txt", size: LocalTextSearch.maximumSourceBytes + 1)
    let urls = try [
      admitted.record.id: write(bytes, named: "large", in: root),
      invalid.record.id: write(cutOffScalar, named: "truncated", in: root),
    ]
    let result = try await LocalFileChecks.run(
      .text("GO🌧 NOW"), candidates: [admitted, invalid, oversized], urls: urls, isLimited: false
    ) { _ in }

    XCTAssertEqual(result.groups, [[admitted.item]])
    XCTAssertEqual(result.skipped, 2)
    XCTAssertTrue(result.isLimited)
  }

  func testDownloadedOCNoteMatchesVisibleTextWithoutSearchingMetadata() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let valid = Data(
      """
      {"type":"doc","content":[{"type":"paragraph","content":[
        {"type":"text","text":"Open"},
        {"type":"text","text":"Cloud","marks":[{"type":"link","attrs":{"href":"https://private.invalid"}}]},
        {"type":"hardBreak"},{"type":"text","text":"Raiun"}]}]}
      """.utf8)
    let ambiguous = Data(
      #"{"type":"doc","content":[{"type":"text","text":"OpenCloud","t\u0065xt":"OpenCloud"}]}"#.utf8
    )
    let admitted = candidate("project.OCNOTE", size: Int64(valid.count), mime: "text/plain")
    let rejected = candidate("ambiguous.ocnote", size: Int64(ambiguous.count))
    let urls = try [
      admitted.record.id: write(valid, named: "note", in: root),
      rejected.record.id: write(ambiguous, named: "invalid", in: root),
    ]
    let result = try await LocalFileChecks.run(
      .text("opencloud"), candidates: [admitted, rejected], urls: urls, isLimited: false
    ) { _ in }
    XCTAssertEqual(result.groups, [[admitted.item]])
    XCTAssertEqual(result.skipped, 1)
    for hidden in ["private", "paragraph", "CloudRaiun"] {
      let result = try await LocalFileChecks.run(
        .text(hidden), candidates: [admitted], urls: urls, isLimited: false
      ) { _ in }
      XCTAssertTrue(result.groups.isEmpty)
      XCTAssertEqual(result.skipped, 0)
    }
  }

  func testOCRRequiresOptInAndListedMIMEWhilePreservingTextMatches() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Data("raiun".utf8)
    let length = Int64(bytes.count)
    let text = candidate("invoice.txt", size: length)
    let mislabeled = candidate("image-without-extension", size: length, mime: " IMAGE/PNG; test=1")
    let untyped = candidate("untyped.png", size: length)
    let unsupported = candidate("scan.png", size: length, mime: "image/gif")
    let images = [mislabeled, untyped, unsupported]
    let urls = try Dictionary(
      uniqueKeysWithValues: ([text] + images).map { source in
        (source.record.id, try write(bytes, named: source.record.id, in: root))
      })

    let plain = try await LocalFileChecks.run(
      .text("raiun"), candidates: images + [text], urls: urls, isLimited: false
    ) { _ in }
    XCTAssertEqual(plain.groups, [[text.item]])
    XCTAssertEqual(plain.skipped, 0)

    let ocr = try await LocalFileChecks.run(
      .textIncludingImages(" raiun "), candidates: images + [text], urls: urls, isLimited: false
    ) { _ in }
    XCTAssertEqual(ocr.groups, [[text.item]])
    XCTAssertEqual(ocr.skipped, 1)
    XCTAssertFalse(ocr.isLimited)
  }

  func testOCRImageSizeCapReportsIncompleteCoverage() async throws {
    let image = candidate(
      "large.jpg", size: LocalImageTextSearch.maximumSourceBytes + 1, mime: "image/jpeg")
    let result = try await LocalFileChecks.run(
      .textIncludingImages("invoice"), candidates: [image], urls: [:], isLimited: false
    ) { _ in }

    XCTAssertTrue(result.groups.isEmpty)
    XCTAssertEqual(result.skipped, 1)
    XCTAssertTrue(result.isLimited)
  }

  @MainActor
  func testOCRFindsRasterTextOnSecondPDFPageOnlyWithOptInAndListedMIME() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = try LocalImageTextSearchTests.makePDF(pageCount: 2, invoiceOnLastPage: true)
    let length = Int64(bytes.count)
    let pdf = candidate("document", size: length, mime: " APPLICATION/PDF; test=1")
    let untyped = candidate("untyped.pdf", size: length)
    let malformed = candidate("malformed.pdf", size: 7, mime: "application/pdf")
    let oversize = candidate(
      "oversize.pdf", size: LocalPDFTextSearch.maximumSourceBytes + 1, mime: "application/pdf")
    let candidates = [pdf, untyped, malformed, oversize]
    let url = try write(bytes, named: "scan", in: root)
    let urls = try [
      pdf.record.id: url,
      untyped.record.id: url,
      malformed.record.id: write(Data("invalid".utf8), named: "invalid", in: root),
    ]

    let plain = try await LocalFileChecks.run(
      .text("invoice"), candidates: candidates, urls: urls, isLimited: false
    ) { _ in }
    XCTAssertTrue(plain.groups.isEmpty)
    XCTAssertEqual(plain.skipped, 0)

    let ocr = try await LocalFileChecks.run(
      .textIncludingImages("invoice"), candidates: candidates, urls: urls, isLimited: false
    ) { _ in }
    XCTAssertEqual(ocr.groups, [[pdf.item]])
    XCTAssertEqual(ocr.skipped, 2)
    XCTAssertTrue(ocr.isLimited)
  }

  func testReadRejectsSymbolicLinksHardLinksAndUnexpectedLengths() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try write(Data("same".utf8), named: "original", in: root)
    let symlink = root.appendingPathComponent("symlink")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: original)
    let hardlink = root.appendingPathComponent("hardlink")
    try FileManager.default.linkItem(at: original, to: hardlink)
    let wrongLength = try write(Data("other".utf8), named: "wrong", in: root)
    let first = candidate("first.txt", size: 4)
    let second = candidate("second.txt", size: 4)
    let third = candidate("third.txt", size: 4)
    let urls = [first.record.id: symlink, second.record.id: hardlink, third.record.id: wrongLength]

    let result = try await LocalFileChecks.run(
      .duplicates, candidates: [first, second, third], urls: urls, isLimited: false
    ) { _ in }

    XCTAssertTrue(result.groups.isEmpty)
    XCTAssertEqual(result.skipped, 3)
    XCTAssertEqual(try Data(contentsOf: original), Data("same".utf8))
  }

  func testDeclinedAdmissionCancelsInsteadOfReturningPartialResults() async throws {
    let item = candidate("first.txt", size: 3)
    do {
      _ = try await LocalFileChecks.run(
        .text("one"), candidates: [item], urls: [:], isLimited: false
      ) { _ in
        throw CancellationError()
      }
      XCTFail("An expired read was allowed to publish")
    } catch is CancellationError {}
  }

  func testOwnerSceneRetirementCancelsDuringAStreamedRead() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Data(repeating: 7, count: 1_024 * 1_024 + 1)
    let a = candidate("first", size: Int64(bytes.count))
    let b = candidate("second", size: Int64(bytes.count))
    let url = try write(bytes, named: "a", in: root)
    do {
      _ = try await LocalFileChecks.run(
        .duplicates, candidates: [a, b], urls: [a.record.id: url], isLimited: false,
        requireScope: { throw CancellationError() }, requireCurrent: { _ in })
      XCTFail("A retired owner scene was allowed to publish")
    } catch is CancellationError {}
  }

  func testLimitsAndInvalidQueryAreExplicit() async throws {
    let size = LocalFileChecks.maximumDuplicateBytes + 1
    let a = candidate("a", size: size)
    let b = candidate("b", size: size)
    let result = try await LocalFileChecks.run(
      .duplicates, candidates: [a, b], urls: [:], isLimited: false
    ) { _ in }
    XCTAssertTrue(result.groups.isEmpty)
    XCTAssertTrue(result.isLimited)
    XCTAssertEqual(result.skipped, 2)
    XCTAssertThrowsError(try LocalFileChecks.Mode.text(" \n ").validated()) {
      XCTAssertEqual($0 as? LocalFileChecks.Failure, .invalidQuery)
    }
    XCTAssertThrowsError(
      try LocalFileChecks.Mode.textIncludingImages(String(repeating: "a", count: 257)).validated()
    ) {
      XCTAssertEqual($0 as? LocalFileChecks.Failure, .invalidQuery)
    }
    XCTAssertThrowsError(
      try LocalFileChecks.Mode.textIncludingImages(String(repeating: "👨‍👩‍👧‍👦", count: 60)).validated()
    ) {
      XCTAssertEqual($0 as? LocalFileChecks.Failure, .invalidQuery)
    }
  }

  private func fixture() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("local-checks-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func write(_ data: Data, named name: String, in root: URL) throws -> URL {
    let file = root.appendingPathComponent(name)
    try data.write(to: file)
    return file
  }

  private func candidate(_ name: String, size: Int64, mime: String? = nil)
    -> LocalFileChecks.Candidate
  {
    let url = URL(string: "https://example.invalid/dav/spaces/personal/")!
    let item = CloudItem(
      id: name, name: name, url: url.appendingPathComponent(name), isFolder: false, size: size,
      modifiedAt: nil, etag: "\"read-only\"", listedContentType: mime)
    return LocalFileChecks.Candidate(
      item: item,
      record: OfflineRecord(accountID: UUID().uuidString, item: item, spaceID: "personal"))
  }
}
