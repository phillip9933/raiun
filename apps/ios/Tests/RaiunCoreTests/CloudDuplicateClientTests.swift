import Foundation
import XCTest

@testable import RaiunCore

final class CloudDuplicateClientTests: XCTestCase {
  private var space: CloudSpace {
    let fixture = SearchFixtures.space
    return CloudSpace(
      id: fixture.id, name: fixture.name, davRoot: fixture.davRoot, rootItemID: fixture.rootItemID,
      isPersonal: true)
  }
  private var root: String {
    SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true)
  }
  private var digest: String { String(repeating: "a1", count: 32) }
  private var checksum: String {
    "<oc:checksums><oc:checksum>SHA256:\(digest)</oc:checksum></oc:checksums>"
  }

  private func item(_ name: String, size: Int64 = 7, version: String = "\"v1\"") -> CloudItem {
    CloudItem(
      id: name, name: name, url: space.davRoot.appendingPathComponent(name), isFolder: false,
      size: size, modifiedAt: nil, etag: version)
  }

  private func row(_ name: String, extra: String, marker: String = "") -> String {
    SearchFixtures.row(
      item(name).url.absoluteString, id: name,
      extra: "<d:getcontentlength>7</d:getcontentlength><d:getetag>\"v1\"</d:getetag>\(extra)",
      integrity: marker)
  }

  private func transport(_ second: String, cancel: Int? = nil) throws -> SearchFixtureTransport {
    var drive = EncryptedSpaceFixtures.drive(
      id: space.id, rootID: space.rootItemID, url: space.davRoot, encrypted: false)
    drive["driveType"] = "personal"
    return SearchFixtureTransport(
      [
        try EncryptedSpaceFixtures.page([drive]), SearchFixtures.report([root]),
        SearchFixtures.report([root, row("a", extra: checksum), second]),
      ], cancelAtRequest: cancel)
  }

  private func compare(_ transport: SearchFixtureTransport, files: [CloudItem]? = nil) async throws
    -> CloudDuplicateReport
  {
    try await OpenCloudClient(account: SearchFixtures.account, transport: transport)
      .compareCloudFiles(
        files ?? [item("a"), item("b")], folder: space.davRoot, folderID: space.rootItemID,
        in: space, credential: SearchFixtures.credential, requireCurrent: {})
  }

  func testOptInUsesOneDepthOneMetadataRequestAndNoFileBody() async throws {
    let other = checksum.replacingOccurrences(
      of: "SHA256:\(digest)", with: "sha-256:\(digest.uppercased()) ADLER32:062c0215")
    let transport = try transport(row("b", extra: other))
    let report = try await compare(transport)
    XCTAssertEqual(report.groups, [[item("a"), item("b")]])
    XCTAssertEqual(report.skipped, 0)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Depth") }, [nil, "0", "1"])
    XCTAssertEqual(requests.last?.url, space.davRoot)
    XCTAssertEqual(
      requests.map {
        String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("<oc:checksums/>")
      },
      [false, false, true])
  }

  func testNoRepeatedSizesNeedsNoRequestAndDuplicateIDsFailClosed() async throws {
    let transport = SearchFixtureTransport([])
    let report = try await compare(transport, files: [item("a"), item("b", size: 8)])
    XCTAssertTrue(report.groups.isEmpty)
    do {
      _ = try await compare(transport, files: [item("a"), item("a")])
      XCTFail("Ambiguous item IDs")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    let zero = try await compare(transport, files: [item("a", size: 0), item("b", size: 0)])
    XCTAssertTrue(zero.groups.isEmpty)
    XCTAssertEqual(zero.skipped, 0)
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testMissingUnsupportedOrWeakEvidenceIsIncomplete() async throws {
    let missing =
      "<d:propstat><d:prop><oc:checksums/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>"
    let absent = row("b", extra: "")
    for other in [
      absent, absent.replacingOccurrences(of: "</d:response>", with: missing + "</d:response>"),
      row("b", extra: checksum.replacingOccurrences(of: "SHA256", with: "ADLER32")),
    ] {
      let result = try await compare(transport(other))
      XCTAssertTrue(result.groups.isEmpty)
      XCTAssertEqual(result.skipped, 1)
    }
    let weak = try await compare(
      transport(row("b", extra: checksum)), files: [item("a"), item("b", version: "W/\"v1\"")])
    XCTAssertEqual(weak.skipped, 1)
    XCTAssertTrue(weak.groups.isEmpty)
  }

  func testEmptyChecksumEntrySkipsOnlyThatFile() async throws {
    let empty = "<oc:checksums><oc:checksum/></oc:checksums>"
    let result = try await compare(transport(row("b", extra: empty)))
    XCTAssertTrue(result.groups.isEmpty)
    XCTAssertEqual(result.skipped, 1)
  }

  func testMalformedDeniedAndConflictingEvidenceNeverReturnsPartialMatches() async throws {
    let normal = row("b", extra: checksum)
    let denied =
      "<d:propstat><d:prop><oc:checksums/></d:prop><d:status>HTTP/1.1 403 Forbidden</d:status></d:propstat>"
    for invalid in [
      normal.replacingOccurrences(of: digest, with: "xyz"),
      normal.replacingOccurrences(
        of: digest, with: "\(digest) SHA-256:\(String(repeating: "0", count: 64))"),
      normal.replacingOccurrences(of: digest, with: "<oc:value>\(digest)</oc:value>"),
      row("b", extra: "").replacingOccurrences(of: "</d:response>", with: denied + "</d:response>"),
      normal.replacingOccurrences(of: "</d:response>", with: denied + "</d:response>"),
      row("b", extra: checksum, marker: "vault"), row("replacement", extra: checksum),
      normal.replacingOccurrences(of: "\"v1\"", with: "\"v2\""),
      normal.replacingOccurrences(of: ">7<", with: ">8<"),
      normal.replacingOccurrences(of: "/b</d:href>", with: "/moved</d:href>"),
    ] {
      do {
        _ = try await compare(transport(invalid))
        XCTFail("Invalid evidence was admitted")
      } catch { XCTAssertTrue(error is CloudError) }
    }
  }

  func testNormalBrowsingIgnoresUnsolicitedHints() async throws {
    let invalid = checksum.replacingOccurrences(of: digest, with: "invalid")
    let transport = SearchFixtureTransport([
      SearchFixtures.report([root, row("a", extra: invalid)])
    ])
    let children = try await OpenCloudClient(account: SearchFixtures.account, transport: transport)
      .children(in: space, credential: SearchFixtures.credential)
    XCTAssertEqual(children, [item("a")])
    let requests = await transport.recorded()
    XCTAssertFalse(
      String(decoding: requests.first?.httpBody ?? Data(), as: UTF8.self).contains("checksums"))
  }

  func testOversizedAndOutOfFolderSnapshotsAreRejectedBeforeNetworking() async throws {
    let transport = SearchFixtureTransport([])
    let outside = CloudItem(
      id: "outside", name: "a", url: SearchFixtures.otherSpace.davRoot.appendingPathComponent("a"),
      isFolder: false, size: 7, modifiedAt: nil, etag: "\"v1\"")
    for invalid in [[outside, item("b")], Array(repeating: item("a"), count: 2_049)] {
      do {
        _ = try await compare(transport, files: invalid)
        XCTFail("Invalid scope was admitted")
      } catch {
        XCTAssertEqual(
          error as? CloudError, invalid.count > 2_048 ? .responseTooLarge : .invalidEndpoint)
      }
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testCancellationDuringListingSuppressesResults() async throws {
    let transport = try transport(row("b", extra: checksum), cancel: 3)
    let client = OpenCloudClient(account: SearchFixtures.account, transport: transport)
    let files = [item("a"), item("b")]
    let selected = space
    let task = Task {
      try await client.compareCloudFiles(
        files, folder: selected.davRoot, folderID: selected.rootItemID, in: selected,
        credential: SearchFixtures.credential, requireCurrent: {})
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled results were returned")
    } catch { XCTAssertTrue(error is CancellationError) }
  }
}
