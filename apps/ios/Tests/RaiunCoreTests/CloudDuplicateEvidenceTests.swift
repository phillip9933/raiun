import Foundation
import XCTest

@testable import RaiunCore

final class CloudDuplicateEvidenceTests: XCTestCase {
  private let folder = URL(string: "https://example.invalid/dav/spaces/home/")!
  private let digest = "SHA256:" + String(repeating: "ab", count: 32)

  private func compare(_ second: String, repeatedID: Bool = false) throws -> CloudDuplicateReport {
    let space = CloudSpace(
      id: "home", name: "Home", davRoot: folder, rootItemID: "root", isPersonal: true)
    let policy = try EndpointPolicy(server: URL(string: "https://example.invalid")!)
    let items = [("one", "\u{e9}"), ("two", repeatedID ? "\u{e9}" : "e\u{301}")].map { name, id in
      CloudItem(
        id: id, name: name, url: folder.appendingPathComponent(name), isFolder: false,
        size: 7, modifiedAt: nil, etag: "\"v1\"")
    }
    let review = try CloudDuplicateReview(items, folder: folder, space: space, policy: policy)
    func row(_ url: URL, _ id: String, _ checksum: String?) -> String {
      let type = checksum == nil ? "<d:collection/>" : ""
      let evidence =
        checksum.map { "<oc:checksums><oc:checksum>\($0)</oc:checksum></oc:checksums>" } ?? ""
      return """
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
        <oc:fileid>\(id)</oc:fileid><d:resourcetype>\(type)</d:resourcetype>
        <d:getcontentlength>7</d:getcontentlength><d:getetag>"v1"</d:getetag>
        <d:getcontenttype/><v:integrity-id/>\(evidence)
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
    }
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(row(folder, "root", nil))\(row(items[0].url, items[0].id, digest))
      \(row(items[1].url, items[1].id, second))</d:multistatus>
      """
    _ = try DavMultistatus.parse(
      Data(xml.utf8), requested: folder, root: folder, policy: policy, children: true,
      expectedID: "root", requireExactSelf: true, inspectChecksums: review.accept)
    return try review.report()
  }

  func testOpaqueIdentifiersRemainByteDistinctThroughoutReview() throws {
    let result = try compare(digest)
    XCTAssertEqual(result.groups.first?.map(\.name), ["one", "two"])
    XCTAssertThrowsError(try compare(digest, repeatedID: true))
  }

  func testEmptyEvidenceIsSkippedButMalformedEvidenceStillFails() throws {
    for empty in ["", " \n"] {
      let result = try compare(empty)
      XCTAssertTrue(result.groups.isEmpty)
      XCTAssertEqual(result.skipped, 1)
    }
    XCTAssertThrowsError(try compare("SHA256:invalid"))
    XCTAssertThrowsError(try compare("<oc:child/>"))
  }
}
