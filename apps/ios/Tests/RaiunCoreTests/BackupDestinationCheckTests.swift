import Foundation
import XCTest

@testable import RaiunCore

final class BackupDestinationCheckTests: XCTestCase {
  private let fixture = BackupDestinationFixture()

  func testCompleteDateFolderListingsDistinguishAbsenceFromExactOccupancy() async throws {
    let missingYear = BackupDestinationTransport(fixture.baseProof + [fixture.baseInventory()])
    let yearResult = try await fixture.check(missingYear)
    XCTAssertEqual(yearResult, .missing)
    let yearRequests = await missingYear.requests
    XCTAssertEqual(yearRequests.count, 4)
    XCTAssertEqual(yearRequests.last?.url, fixture.base)

    let missingFile = BackupDestinationTransport(fixture.pathProof + [fixture.monthInventory()])
    let fileResult = try await fixture.check(missingFile)
    XCTAssertEqual(fileResult, .missing)

    let occupied = BackupDestinationTransport(fixture.occupiedProof)
    let occupiedResult = try await fixture.check(occupied)
    guard case .occupied(let item) = occupiedResult else {
      return XCTFail("An existing file must count as occupied without comparing contents")
    }
    XCTAssertEqual(item.id, "photo")
    let requests = await occupied.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"] + Array(repeating: "PROPFIND", count: 5))
  }

  func testUnverifiedOrAmbiguousDestinationCannotProveAbsence() async throws {
    let empty = fixture.monthInventory()
    for response in [
      HTTPResponse(status: 403, body: Data()),
      HTTPResponse(status: 404, body: Data()),
      HTTPResponse(status: 207, body: empty.body, link: "<next>; rel=next"),
      HTTPResponse(status: 207, body: empty.body, contentRange: "items 0-0/2"),
      fixture.xml([fixture.collection(fixture.month, id: "replacement")]),
      fixture.xml([]),
      fixture.monthInventory([fixture.file(named: "PICTURE.JPG")]),
      fixture.monthInventory([
        fixture.file(), fixture.file(named: "PICTURE.JPG", id: "second"),
      ]),
      fixture.monthInventory([fixture.file(marker: "vault-marker")]),
      fixture.monthInventory([fixture.file(status: "403 Forbidden")]),
      fixture.monthInventory([fixture.file(includeMarker: false)]),
    ] {
      let transport = BackupDestinationTransport(fixture.pathProof + [response])
      do {
        _ = try await fixture.check(transport)
        XCTFail("An uncertain listing must reject the backup preflight")
      } catch {
        XCTAssertFalse(error is CancellationError)
      }
      let count = await transport.requests.count
      XCTAssertEqual(count, 6)
    }
    let blocked = BackupDestinationTransport(
      fixture.baseProof + [fixture.baseInventory([fixture.file(at: fixture.year)])])
    do {
      _ = try await fixture.check(blocked)
      XCTFail("A file cannot be traversed as a date folder")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let escaped = BackupDestinationTransport([])
    do {
      _ = try await fixture.check(
        escaped, destination: fixture.root.appendingPathComponent("photo"))
      XCTFail("A sibling outside the selected backup folder cannot be checked")
    } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    let escapedRequests = await escaped.requests
    XCTAssertTrue(escapedRequests.isEmpty)
  }

  func testIdenticalRequiresFullConditionalStreamAndFreshFolderAndFileIdentity() async throws {
    let bytes = Data(repeating: 41, count: 128 * 1024 + 1)
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: stage, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: stage) }
    for (serverBytes, expected) in [
      (bytes, true), (Data(repeating: 42, count: bytes.count), false),
    ] {
      let transport = BackupDestinationTransport(
        fixture.occupiedProof + [fixture.content(serverBytes)] + fixture.occupiedProof
          + [fixture.xml([fixture.file()])])
      let matches = try await fixture.compare(transport, stage: stage)
      XCTAssertEqual(matches, expected)
      let requests = await transport.requests
      let fileRead = try XCTUnwrap(
        requests.first { $0.httpMethod == "GET" && $0.url == fixture.file })
      XCTAssertEqual(fileRead.value(forHTTPHeaderField: "If-Match"), fixture.etag)
      XCTAssertEqual(fileRead.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
      XCTAssertEqual(requests.last?.url, fixture.file)
      XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0")
    }
  }

  func testSameLengthSourceChangeDuringConditionalDownloadStopsIdenticalSkip() async throws {
    let bytes = Data(repeating: 41, count: Int(fixture.length))
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: stage, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: stage) }
    let transport = BackupDestinationTransport(
      fixture.occupiedProof + [fixture.content(bytes)], replaceSource: stage)
    do {
      _ = try await fixture.compare(transport, stage: stage)
      XCTFail("A matching first read must not hide a new local version")
    } catch {
      XCTAssertEqual(error as? FileUploadError, .sourceChanged)
    }
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 7)
  }

  func testSameBytesDoNotPassAfterParentReplacementOrVersionChange() async throws {
    let bytes = Data(repeating: 41, count: 128 * 1024 + 1)
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: stage, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: stage) }
    let replacement =
      fixture.baseProof + [
        fixture.baseInventory([fixture.collection(fixture.year, id: "year")]),
        fixture.xml([
          fixture.collection(fixture.year, id: "year"),
          fixture.collection(fixture.month, id: "replacement"),
        ]),
        fixture.xml([fixture.collection(fixture.month, id: "replacement"), fixture.file()]),
      ]
    for after in [
      replacement,
      fixture.pathProof + [fixture.monthInventory([fixture.file(etag: #""v2""#)])],
      fixture.occupiedProof + [fixture.xml([fixture.file(id: "replacement")])],
    ] {
      let transport = BackupDestinationTransport(
        fixture.occupiedProof + [fixture.content(bytes)] + after)
      do {
        _ = try await fixture.compare(transport, stage: stage)
        XCTFail("Matching bytes on a replaced destination must not count as identical")
      } catch {
        XCTAssertFalse(error is CancellationError)
      }
    }
    let revoked = BackupDestinationTransport(
      fixture.occupiedProof + [fixture.content(bytes)], revokeAfter: 7)
    do {
      _ = try await fixture.compare(revoked, stage: stage)
      XCTFail("Revocation during the file read must stop comparison")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await revoked.requests
    XCTAssertEqual(requests.count, 7)
  }
}

private actor BackupDestinationTransport: HTTPTransport, FileDownloadTransport {
  private var replies: [HTTPResponse]
  private let revokeAfter: Int?
  private let replaceSource: URL?
  private(set) var requests: [URLRequest] = []

  init(_ replies: [HTTPResponse], revokeAfter: Int? = nil, replaceSource: URL? = nil) {
    self.replaceSource = replaceSource
    self.replies = replies
    self.revokeAfter = revokeAfter
  }

  func requireCurrent() throws {
    if requests.count == revokeAfter { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !replies.isEmpty else { throw CloudError.network }
    let reply = replies.removeFirst()
    return HTTPResponse(
      status: reply.status, body: reply.body, contentRange: reply.contentRange,
      url: reply.url ?? request.url, etag: reply.etag, contentLength: reply.contentLength,
      link: reply.link)
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    let response = try send(request, maximumResponseBytes: Int.max)
    if let replaceSource {
      try Data(repeating: 42, count: response.body.count).write(to: replaceSource)
    }
    let headers = [
      "ETag": try XCTUnwrap(response.etag), "Content-Length": "\(response.body.count)",
    ]
    try await validate(
      .init(url: try XCTUnwrap(response.url), status: response.status, headers: headers))
    for start in stride(from: 0, to: response.body.count, by: 64 * 1024) {
      let end = min(start + 64 * 1024, response.body.count)
      try await consume(response.body.subdata(in: start..<end))
    }
  }
}

private struct BackupDestinationFixture {
  let server = URL(string: "https://cloud.example.test")!
  let root = URL(string: "https://cloud.example.test/dav/spaces/space")!
  let credential = AccessCredential.bearer("synthetic-token")
  let etag = #""v1""#
  let length: Int64 = 128 * 1024 + 1
  var base: URL { root.appendingPathComponent("Backup") }
  var year: URL { base.appendingPathComponent("2026") }
  var month: URL { year.appendingPathComponent("12") }
  var file: URL { month.appendingPathComponent("picture.jpg") }
  var space: CloudSpace {
    CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root", isPersonal: true)
  }

  var baseProof: [HTTPResponse] {
    let graph =
      #"{"value":[{"id":"space","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"\#(root)"}}]}"#
    return [
      HTTPResponse(status: 200, body: Data(graph.utf8)),
      xml([collection(root, id: "root")]), xml([collection(base, id: "backup")]),
    ]
  }

  var pathProof: [HTTPResponse] {
    baseProof + [
      baseInventory([collection(year, id: "year")]),
      xml([collection(year, id: "year"), collection(month, id: "month")]),
    ]
  }

  var occupiedProof: [HTTPResponse] { pathProof + [monthInventory([file()])] }

  func check(_ transport: BackupDestinationTransport, destination: URL? = nil) async throws
    -> BackupDestinationCheck
  {
    try await client(transport).backupDestinationCheck(
      destination: destination ?? file, under: base, expectedBaseID: "backup", in: space,
      credential: credential, requireCurrent: { try await transport.requireCurrent() })
  }

  func compare(_ transport: BackupDestinationTransport, stage: URL) async throws -> Bool {
    let item = CloudItem(
      id: "photo", name: "picture.jpg", url: file, isFolder: false, size: length, modifiedAt: nil,
      etag: etag)
    return try await client(transport).backupContentsMatch(
      item: item, under: base, expectedBaseID: "backup",
      in: space, credential: credential,
      requireCurrent: { try await transport.requireCurrent() },
      sourceDigest: { length in
        try await OpenCloudClient.backupStageDigest(
          stage, length: length, requireCurrent: { try await transport.requireCurrent() })
      })
  }

  private func client(_ transport: BackupDestinationTransport) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(id: "account", server: server, displayName: "Synthetic"),
      transport: transport)
  }

  func xml(_ rows: [String]) -> HTTPResponse {
    let body = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(rows.joined())
      </d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(body.utf8))
  }

  func baseInventory(_ rows: [String] = []) -> HTTPResponse {
    xml([collection(base, id: "backup")] + rows)
  }

  func monthInventory(_ rows: [String] = []) -> HTTPResponse {
    xml([collection(month, id: "month")] + rows)
  }

  func content(_ bytes: Data) -> HTTPResponse {
    HTTPResponse(status: 200, body: bytes, etag: etag)
  }

  func collection(_ url: URL, id: String) -> String {
    row(url.path + "/", id: id, type: "<d:collection/>", metadata: "<v:integrity-id/>")
  }

  func file(
    at url: URL? = nil, named name: String = "picture.jpg", id: String = "photo",
    etag: String = #""v1""#, marker: String = "", includeMarker: Bool = true, status: String? = nil
  ) -> String {
    let metadata = """
      <d:getcontentlength>\(length)</d:getcontentlength><d:getetag>\(etag)</d:getetag>
      \(includeMarker ? "<v:integrity-id>\(marker)</v:integrity-id>" : "")
      """
    return row(
      (url ?? month.appendingPathComponent(name)).path, id: id, type: "", metadata: metadata,
      status: status)
  }

  private func row(
    _ path: String, id: String, type: String, metadata: String, status: String? = nil
  ) -> String {
    """
    <d:response><d:href>\(path)</d:href>
    \(status.map { "<d:status>HTTP/1.1 \($0)</d:status>" } ?? "")
    <d:propstat><d:prop><d:resourcetype>\(type)</d:resourcetype><oc:fileid>\(id)</oc:fileid>
    <d:getcontenttype/>\(metadata)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
    </d:response>
    """
  }
}
