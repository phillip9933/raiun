import Foundation
import XCTest

@testable import RaiunCore

final class FolderSyncRemoteTests: XCTestCase {
  private let fixture = FolderSyncFixture()

  func testInventoryRetainsHiddenOccupiedAndUnverifiableRows() async throws {
    let response = fixture.listing([
      fixture.file("note.txt"), fixture.file(".hidden"), fixture.childFolder("Archive"),
      fixture.file("weak.txt", etag: #"W/"v1""#), fixture.file("size-unknown", size: nil),
      fixture.file("large", size: FolderSyncReview.maximumFileBytes + 1),
      fixture.file("Vault.vault"),
      fixture.file("Opaque", contentType: "application/vnd.opencloud.vault; charset=utf-8"),
    ])
    let transport = FolderSyncTransport(fixture.verification + [response])
    let entries = try await fixture.inventory(transport).entries
    XCTAssertEqual(
      entries.map(\.name),
      [
        "note.txt", ".hidden", "Archive", "weak.txt", "size-unknown", "large", "Vault.vault",
        "Opaque",
      ])
    let observation = entries.map { entry in
      switch entry.value {
      case .file(let version): "\(version.resourceID) \(version.etag)"
      case .nonFile: "occupied"
      case .unverified: "unverified"
      case .missing: "missing"
      }
    }
    XCTAssertEqual(
      observation,
      [
        #"file-note.txt "v1""#, "unverified", "occupied", "unverified", "unverified", "unverified",
        "occupied", "occupied",
      ])
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "1")
  }

  func testIncompleteAndMisdirectedListingsCannotAuthorizeAbsence() async throws {
    let listing = fixture.listing([])
    let invalid = [
      HTTPResponse(status: 207, body: listing.body, contentRange: "items 0-0/2"),
      HTTPResponse(status: 207, body: listing.body, link: #"<?page=2>; rel="next""#),
      HTTPResponse(status: 207, body: listing.body, url: fixture.root),
      fixture.xml([fixture.file("note.txt")]),
      fixture.listing([fixture.file("note.txt", href: "/dav/spaces/space/Another/note.txt")]),
      fixture.listing([fixture.file("note.txt", href: "https://different.example.test/note.txt")]),
      fixture.listing([fixture.file("note.txt", listedName: "different.txt")]),
      fixture.listing([fixture.file("note.txt", status: "HTTP/1.1 206 Partial Content")]),
    ]
    for response in invalid {
      let transport = FolderSyncTransport(fixture.verification + [response])
      do {
        _ = try await fixture.upload(transport)
        XCTFail("Unproved absence authorized a write")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    }
  }

  func testFolderMustBeExactOrdinaryPersonalOrProjectBinding() async throws {
    let routes = [
      [fixture.graph(type: "virtual")],
      [
        fixture.graph(), fixture.xml([fixture.collection(fixture.root, id: "root")]),
        fixture.xml([fixture.collection(fixture.folder, id: "replacement-folder")]),
      ],
      [
        fixture.graph(), fixture.xml([fixture.collection(fixture.root, id: "root")]),
        fixture.xml([fixture.collection(fixture.folder, id: "folder", encrypted: true)]),
      ],
    ]
    for route in routes {
      let transport = FolderSyncTransport(route)
      do {
        _ = try await fixture.inventory(transport)
        XCTFail("Invalid Space or folder was admitted")
      } catch {
        XCTAssertTrue(error is CloudError || error is OrdinaryPlacementError)
      }
      let depths = await transport.requests.compactMap { $0.value(forHTTPHeaderField: "Depth") }
      XCTAssertFalse(depths.contains("1"))
    }
  }

  func testConditionalDownloadRequiresExactVersionAndPostReadItemBinding() async throws {
    let transport = FolderSyncTransport(fixture.readStart + [fixture.content()] + fixture.readEnd)
    let result = try await fixture.download(transport)
    XCTAssertEqual(result, fixture.bytes)
    let requests = await transport.requests
    XCTAssertEqual(requests[4].url, fixture.fileURL)
    XCTAssertEqual(requests[4].value(forHTTPHeaderField: "If-Match"), fixture.etag)
    XCTAssertEqual(requests[4].value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(requests.last?.url, fixture.fileURL)
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0")
    let limits = await transport.limits
    XCTAssertEqual(limits[4], fixture.bytes.count)
  }

  func testChangedOrAliasReviewNeverReadsBody() async throws {
    let listings = [
      fixture.listing([fixture.file("note.txt", explicitID: "replacement")]),
      fixture.listing([fixture.file("note.txt", etag: #""new""#)]),
      fixture.listing([fixture.file("note.txt"), fixture.file("NOTE.txt")]),
      fixture.listing([fixture.file("NOTE.txt")]),
    ]
    for listing in listings {
      let transport = FolderSyncTransport(fixture.verification + [listing])
      do {
        _ = try await fixture.download(transport)
        XCTFail("A stale or ambiguous row reached GET")
      } catch {
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let count = await transport.requests.count
      XCTAssertEqual(count, 4)
    }
  }

  func testUnverifiedGETOrReplacedPostReadItemDoesNotReleaseBytes() async throws {
    let badResponses = [
      fixture.content(etag: nil), fixture.content(etag: #""changed""#),
      fixture.content(contentRange: "bytes 0-3/4"), fixture.content(encoding: "gzip"),
      fixture.content(headerLength: "5"), fixture.content(bytes: Data([1])),
      fixture.content(bytes: Data([1, 2, 3, 4, 5])),
      fixture.content(url: fixture.folder.appendingPathComponent("other.txt")),
    ]
    for response in badResponses {
      let transport = FolderSyncTransport(fixture.readStart + [response])
      do {
        _ = try await fixture.download(transport)
        XCTFail("Unverified response escaped")
      } catch {
        XCTAssertTrue(error is CloudError || error is FileDownloadError)
      }
      let count = await transport.requests.count
      XCTAssertEqual(count, 5)
    }
    let replaced = fixture.xml([fixture.file("note.txt", explicitID: "replacement")])
    let transport = FolderSyncTransport(
      fixture.readStart + [fixture.content()] + fixture.verification + [replaced])
    do {
      _ = try await fixture.download(transport)
      XCTFail("An identically versioned replacement escaped")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
  }

  func testUploadReturnsVersionOnlyForTheExactBytesReadBack() async throws {
    let created = HTTPResponse(status: 201, body: Data(), etag: fixture.etag)
    let prefix =
      fixture.verification + [fixture.listing([]), fixture.absent, created]
      + fixture.readStart
    let transport = FolderSyncTransport(prefix + [fixture.content()] + fixture.readEnd)
    let result = try await fixture.upload(transport)
    XCTAssertEqual(result, fixture.version)
    let requests = await transport.requests
    XCTAssertEqual(requests[4].httpMethod, "HEAD")
    XCTAssertEqual(requests[4].url, fixture.fileURL)
    let put = requests[5]
    XCTAssertEqual(put.httpMethod, "PUT")
    XCTAssertEqual(put.url, fixture.fileURL)
    XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(put.value(forHTTPHeaderField: "If-Match"))
    XCTAssertEqual(put.httpBody, fixture.bytes)

    let wrong = fixture.content(bytes: Data([4, 3, 2, 1]))
    let corrupted = FolderSyncTransport(prefix + [wrong] + fixture.readEnd)
    do {
      _ = try await fixture.upload(corrupted)
      XCTFail("Matching size but different bytes became a fingerprint")
    } catch {
      XCTAssertEqual(error as? CloudError, .preconditionRequired)
    }
  }

  func testUploadDoesNotSubmitInKnownConflictOrRetryAnUncertainWrite() async throws {
    let existing = fixture.listing([fixture.file("NOTE.txt")])
    let occupied = FolderSyncTransport(fixture.verification + [existing])
    do {
      _ = try await fixture.upload(occupied)
      XCTFail("Case alias was overwritten")
    } catch {
      XCTAssertEqual(error as? FileUploadError, .destinationOccupied)
    }
    let occupiedMethods = await occupied.requests.map(\.httpMethod)
    XCTAssertFalse(occupiedMethods.contains("HEAD"))
    XCTAssertFalse(occupiedMethods.contains("PUT"))

    let empty = fixture.verification + [fixture.listing([])]
    let denied = FolderSyncTransport(empty + [HTTPResponse(status: 403, body: Data())])
    do {
      _ = try await fixture.upload(denied)
      XCTFail("A denied HEAD authorized a write")
    } catch {
      XCTAssertEqual(error as? CloudError, .http(403))
    }
    let deniedMethods = await denied.requests.map(\.httpMethod)
    XCTAssertEqual(deniedMethods.last, "HEAD")

    for status in [200, 204, 412] {
      let transport = FolderSyncTransport(
        empty + [fixture.absent, HTTPResponse(status: status, body: Data())])
      do {
        _ = try await fixture.upload(transport)
        XCTFail("A non-create response was accepted")
      } catch {
        XCTAssertEqual(error as? CloudError, .http(status))
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.suffix(2), ["HEAD", "PUT"])
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
    }
  }

  func testReviewedEditUsesOnlyIfMatchAndVerifiesTheNewVersionAndBytes() async throws {
    let acknowledgements = [
      HTTPResponse(status: 200, body: Data(), etag: fixture.editedETag),
      HTTPResponse(status: 204, body: Data()),
    ]
    for acknowledgement in acknowledgements {
      let transport = FolderSyncTransport(fixture.editStart + [acknowledgement] + fixture.editEnd)
      let result = try await fixture.uploadEdit(transport)
      XCTAssertEqual(result.resourceID, fixture.version.resourceID)
      XCTAssertEqual(result.etag, fixture.editedETag)
      let requests = await transport.requests
      let puts = requests.filter { $0.httpMethod == "PUT" }
      XCTAssertEqual(puts.count, 1)
      let put = try XCTUnwrap(puts.first)
      XCTAssertEqual(put.url, fixture.fileURL)
      XCTAssertEqual(put.value(forHTTPHeaderField: "If-Match"), fixture.etag)
      XCTAssertNil(put.value(forHTTPHeaderField: "If-None-Match"))
      XCTAssertFalse(requests.contains { $0.httpMethod == "HEAD" })
      XCTAssertEqual(put.httpBody, fixture.editedBytes)
      let reads = requests.filter { $0.httpMethod == "GET" && $0.url == fixture.fileURL }
      XCTAssertEqual(
        reads.map { $0.value(forHTTPHeaderField: "If-Match") },
        [
          fixture.etag, fixture.editedETag,
        ])
    }
  }

  func testReviewedEditRequiresTheOriginalIdentityVersionAndBytesBeforePUT() async throws {
    let routes = [
      fixture.verification + [
        fixture.listing([fixture.file("note.txt", explicitID: "replacement")])
      ],
      fixture.verification + [
        fixture.listing([fixture.file("note.txt", etag: fixture.editedETag)])
      ],
      fixture.readStart + [fixture.content(bytes: fixture.editedBytes)] + fixture.readEnd,
    ]
    for replies in routes {
      let transport = FolderSyncTransport(replies)
      do {
        _ = try await fixture.uploadEdit(transport)
        XCTFail("An unverified baseline reached replacement")
      } catch {
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertFalse(methods.contains("PUT"))
    }
  }

  func testReviewedEditDoesNotRetryOrAcceptUncertainReplacement() async throws {
    let acknowledgement = HTTPResponse(status: 204, body: Data())
    let substituted = fixture.file("note.txt", explicitID: "replacement", etag: fixture.editedETag)
    let substitutedRead = fixture.verification + [fixture.listing([substituted])]
    let corruptContent = fixture.content(etag: fixture.editedETag)
    let corruptRead = fixture.editEndPrefix + [corruptContent] + fixture.editEndSuffix
    let differentAcknowledgement = HTTPResponse(status: 204, body: Data(), etag: fixture.etag)
    let postWrite: [[HTTPResponse]] = [
      [HTTPResponse(status: 201, body: Data())],
      [HTTPResponse(status: 302, body: Data())],
      [HTTPResponse(status: 412, body: Data())],
      [HTTPResponse(status: 204, body: Data(), url: fixture.folder)],
      [acknowledgement] + fixture.readStart,  // The tag did not change.
      [acknowledgement] + substitutedRead,
      [acknowledgement] + corruptRead,
      [differentAcknowledgement] + fixture.editEndPrefix,
    ]
    for replies in postWrite {
      let transport = FolderSyncTransport(fixture.editStart + replies)
      do {
        _ = try await fixture.uploadEdit(transport)
        XCTFail("An unverified replacement became a new version")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
    }
  }

  func testReviewedEditRechecksAdmissionBeforeAndAfterPUT() async throws {
    let before = FolderSyncTransport(fixture.editStart, stopAfterCount: fixture.editStart.count)
    let after = FolderSyncTransport(
      fixture.editStart + [HTTPResponse(status: 204, body: Data())], stopAfter: "PUT")
    for (transport, expectedWrites) in [(before, 0), (after, 1)] {
      do {
        _ = try await fixture.uploadEdit(transport)
        XCTFail("A revoked edit was accepted")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, expectedWrites)
    }
  }

  func testRevokedAdmissionAndUnsafeNamesDoNotReachPUT() async throws {
    let transport = FolderSyncTransport(
      fixture.verification + [fixture.listing([]), fixture.absent], stopAfter: "HEAD")
    do {
      _ = try await fixture.upload(transport)
      XCTFail("Admission was not rechecked after HEAD")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let methods = await transport.requests.map(\.httpMethod)
    XCTAssertFalse(methods.contains("PUT"))

    let unused = FolderSyncTransport([])
    for name in ["../note.txt", "safe／slash", ".hidden", "Locked.vault", "Raiun Server Copy-1"] {
      do {
        _ = try await fixture.upload(unused, name: name)
        XCTFail("Unsafe filename was accepted")
      } catch {
        XCTAssertTrue(
          error as? CloudError == .invalidName || error as? CloudError == .vaultUnsupported)
      }
    }
    do {
      let oversized = Data(count: FolderSyncReview.maximumFileBytes + 1)
      _ = try await fixture.upload(unused, bytes: oversized)
      XCTFail("Oversized payload was accepted")
    } catch {
      XCTAssertEqual(error as? CloudError, .responseTooLarge)
    }
    let count = await unused.requests.count
    XCTAssertEqual(count, 0)
  }
}

private actor FolderSyncTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private let stopAfter: String?
  private let stopAfterCount: Int?
  private(set) var requests: [URLRequest] = []
  private(set) var limits: [Int] = []

  init(_ replies: [HTTPResponse], stopAfter: String? = nil, stopAfterCount: Int? = nil) {
    self.replies = replies
    self.stopAfter = stopAfter
    self.stopAfterCount = stopAfterCount
  }

  func requireCurrent() throws {
    if let stopAfter, requests.last?.httpMethod == stopAfter { throw CancellationError() }
    if requests.count == stopAfterCount { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    guard !replies.isEmpty else { throw CloudError.network }
    let reply = replies.removeFirst()
    return HTTPResponse(
      status: reply.status, body: reply.body, contentRange: reply.contentRange,
      url: reply.url ?? request.url, etag: reply.etag, contentEncoding: reply.contentEncoding,
      contentLength: reply.contentLength, link: reply.link)
  }
}

private struct FolderSyncFixture {
  let server = URL(string: "https://cloud.example.test")!
  let root = URL(string: "https://cloud.example.test/dav/spaces/space")!
  var folder: URL { root.appendingPathComponent("Pair") }
  var fileURL: URL { folder.appendingPathComponent("note.txt") }
  let etag = #""v1""#
  let bytes = Data([1, 2, 3, 4])
  let editedETag = #""v2""#
  let editedBytes = Data([4, 3, 2, 1])
  let absent = HTTPResponse(status: 404, body: Data())
  let credential = AccessCredential.bearer("synthetic-token")
  var version: FolderSyncDecision.Remote { .init(resourceID: "file-note.txt", etag: etag)! }
  var space: CloudSpace {
    CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root", isPersonal: true)
  }
  var verification: [HTTPResponse] {
    [graph(), xml([collection(root, id: "root")]), xml([collection(folder, id: "folder")])]
  }
  var readStart: [HTTPResponse] { verification + [listing([file("note.txt")])] }
  var readEnd: [HTTPResponse] {
    verification + [xml([file("note.txt")])]
  }
  var editStart: [HTTPResponse] { readStart + [content()] + readEnd }
  var editEndPrefix: [HTTPResponse] {
    verification + [listing([file("note.txt", etag: editedETag)])]
  }
  var editEndSuffix: [HTTPResponse] {
    verification + [xml([file("note.txt", etag: editedETag)])]
  }
  var editEnd: [HTTPResponse] {
    editEndPrefix + [content(bytes: editedBytes, etag: editedETag)] + editEndSuffix
  }

  func graph(type: String = "personal") -> HTTPResponse {
    let raw =
      #"{"value":[{"id":"space","name":"Personal","driveType":"\#(type)","root":{"id":"root","webDavUrl":"\#(root)"}}]}"#
    return HTTPResponse(status: 200, body: Data(raw.utf8))
  }

  func xml(_ rows: [String]) -> HTTPResponse {
    let raw = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(rows.joined())
      </d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(raw.utf8))
  }

  func listing(_ children: [String]) -> HTTPResponse {
    xml([collection(folder, id: "folder")] + children)
  }

  func childFolder(_ name: String) -> String {
    collection(folder.appendingPathComponent(name), id: "folder-\(name)")
  }

  func collection(_ url: URL, id: String, encrypted: Bool = false) -> String {
    row(
      href: url.path + "/", id: id, resource: "<d:collection/>",
      metadata:
        "<d:getcontenttype/>\(encrypted ? "<v:integrity-id>proof</v:integrity-id>" : "<v:integrity-id/>")"
    )
  }

  func file(
    _ name: String, explicitID: String? = nil, href: String? = nil, listedName: String? = nil,
    etag: String = #""v1""#, size: Int? = 4, contentType: String = "text/plain",
    status: String? = nil
  ) -> String {
    let length = size.map { "<d:getcontentlength>\($0)</d:getcontentlength>" } ?? ""
    let display = listedName.map { "<oc:name>\($0)</oc:name>" } ?? ""
    let metadata = """
      <d:getcontenttype>\(contentType)</d:getcontenttype><v:integrity-id/>
      <d:getetag>\(etag)</d:getetag>\(length)\(display)
      """
    return row(
      href: href ?? folder.appendingPathComponent(name).path, id: explicitID ?? "file-\(name)",
      resource: "", metadata: metadata, status: status)
  }

  private func row(
    href: String, id: String, resource: String, metadata: String, status: String? = nil
  ) -> String {
    let responseStatus = status.map { "<d:status>\($0)</d:status>" } ?? ""
    return """
      <d:response><d:href>\(href)</d:href>\(responseStatus)<d:propstat><d:prop>
      <d:resourcetype>\(resource)</d:resourcetype><oc:fileid>\(id)</oc:fileid>\(metadata)
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
  }

  func content(
    bytes: Data? = nil, etag: String? = #""v1""#, contentRange: String? = nil,
    encoding: String? = nil, headerLength: String? = nil, url: URL? = nil
  ) -> HTTPResponse {
    HTTPResponse(
      status: 200, body: bytes ?? self.bytes, contentRange: contentRange, url: url,
      etag: etag, contentEncoding: encoding, contentLength: headerLength)
  }

  func inventory(_ transport: FolderSyncTransport) async throws
    -> FolderSyncReview.Inventory<FolderSyncDecision.Remote>
  {
    try await client(transport).folderSyncInventory(
      space: space, folder: folder, folderID: "folder", credential: credential,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func download(_ transport: FolderSyncTransport) async throws -> Data {
    try await client(transport).folderSyncDownload(
      name: "note.txt", expected: version, space: space, folder: folder, folderID: "folder",
      credential: credential, requireCurrent: { try await transport.requireCurrent() })
  }

  func upload(_ transport: FolderSyncTransport, name: String = "note.txt", bytes: Data? = nil)
    async throws -> FolderSyncDecision.Remote
  {
    try await client(transport).folderSyncUpload(
      name: name, bytes: bytes ?? self.bytes, space: space, folder: folder, folderID: "folder",
      credential: credential, requireCurrent: { try await transport.requireCurrent() })
  }

  func uploadEdit(_ transport: FolderSyncTransport) async throws -> FolderSyncDecision.Remote {
    let fingerprint = try XCTUnwrap(
      FolderSyncDecision.Local(
        sha256: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"))
    return try await client(transport).folderSyncUploadEdit(
      name: "note.txt", bytes: editedBytes, previous: .init(local: fingerprint, remote: version),
      space: space, folder: folder, folderID: "folder", credential: credential,
      requireCurrent: { try await transport.requireCurrent() })
  }

  private func client(_ transport: FolderSyncTransport) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(id: "account", server: server, displayName: "Example"),
      transport: transport)
  }
}
