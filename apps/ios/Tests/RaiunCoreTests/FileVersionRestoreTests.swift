import Foundation
import XCTest

@testable import RaiunCore

private actor VersionRestoreFixture: HTTPTransport, FileDownloadTransport, FileUploadTransport {
  enum Scenario: Sendable {
    case success, identical, changedHistory, shortHistory, changedCurrent, missingAlias
    case rejected, lostReply, wrongReadback, changedReadbackIdentity
  }

  static let account = FileVersionsFixtures.account
  static let space = CloudSpace(
    id: "storage$space", name: "Personal",
    davRoot: account.server.appendingPathComponent("dav/spaces/storage$space"),
    rootItemID: "storage$space!space", isPersonal: true)
  static let fileURL = space.davRoot.appendingPathComponent("Plan.txt")
  static let aliasURL = account.server.appendingPathComponent(
    "dav/spaces/storage$space!file", isDirectory: true)
  static let collection = account.server.appendingPathComponent(
    "dav/meta/storage$space!file/v", isDirectory: true)
  static let revisionURL = collection.appendingPathComponent("version")
  static let credential = FileVersionsFixtures.credential
  static let older = Data("old bytes".utf8)
  static let newer = Data("new bytes".utf8)
  static let version = RemoteFileVersion(
    id: "version", modifiedAt: nil, size: Int64(older.count), etag: "\"old\"")

  private let scenario: Scenario
  private var wrote = false
  private var openedHistory = false
  private var uploadRequests: [URLRequest] = []
  private var readRequests: [URLRequest] = []

  init(_ scenario: Scenario) { self.scenario = scenario }

  static func file(
    id: String = "storage$space!file", tag: String = "\"current\"", permissions: String = "W"
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Plan.txt", url: fileURL, isFolder: false,
      size: Int64(newer.count), modifiedAt: nil, etag: tag, permissions: permissions)
  }

  static func listing(
    item: CloudItem = file(), version: RemoteFileVersion = version
  ) -> FileVersionListing {
    FileVersionListing(accountID: account.id, space: space, item: item, versions: [version])
  }

  private var file: CloudItem {
    if wrote {
      let id = scenario == .changedReadbackIdentity ? "storage$space!other" : Self.file().id
      return Self.file(id: id, tag: "\"restored\"")
    }
    if openedHistory && scenario == .changedCurrent { return Self.file(tag: "\"newer\"") }
    return Self.file()
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    readRequests.append(request)
    let url = try XCTUnwrap(request.url)
    if request.httpMethod == "GET" {
      let json = try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": Self.space.id, "name": Self.space.name, "driveType": "personal",
            "root": ["id": Self.space.rootItemID, "webDavUrl": Self.space.davRoot.absoluteString],
          ]
        ]
      ])
      return HTTPResponse(status: 200, body: json, url: url)
    }
    XCTAssertEqual(request.httpMethod, "PROPFIND")
    let root = SearchFixtures.row(
      Self.space.davRoot.absoluteString, id: Self.space.rootItemID, folder: true)
    let row = SearchFixtures.row(
      file.url.absoluteString, id: file.id,
      extra:
        "<d:getcontentlength>\(file.size ?? 0)</d:getcontentlength><d:getetag>\(file.etag ?? "")</d:getetag><oc:permissions>W</oc:permissions>"
    )
    let rows: [String]
    if url.absoluteString == Self.collection.absoluteString {
      let etag = scenario == .changedHistory ? "\"changed\"" : "\"old\""
      rows = [
        FileVersionsFixtures.row(
          Self.revisionURL.absoluteString, size: String(Self.older.count),
          extra: "<d:getetag>\(etag)</d:getetag>")
      ]
    } else if url.path == Self.space.davRoot.path {
      rows = request.value(forHTTPHeaderField: "Depth") == "1" ? [root, row] : [root]
    } else {
      XCTAssertEqual(url.path, Self.fileURL.path)
      rows = [row]
    }
    let data = SearchFixtures.document(rows)
    XCTAssertLessThanOrEqual(data.count, maximumResponseBytes)
    return HTTPResponse(status: 207, body: data, url: url)
  }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    readRequests.append(request)
    let url = try XCTUnwrap(request.url)
    let body: Data
    let tag: String
    let status: Int
    if url == Self.revisionURL {
      body = Self.older
      tag = "\"old\""
      status = 200
    } else {
      XCTAssertTrue(url == Self.fileURL || url == Self.aliasURL)
      status = url == Self.aliasURL && scenario == .missingAlias ? 404 : 200
      body =
        (wrote && scenario != .wrongReadback) || scenario == .identical ? Self.older : Self.newer
      tag = try XCTUnwrap(file.etag)
    }
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), tag)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    try await validate(
      FileDownloadMetadata(
        url: url, status: status, headers: ["ETag": tag, "Content-Length": String(body.count)]))
    if request.httpMethod == "GET" {
      if url == Self.revisionURL {
        openedHistory = true
        if scenario == .shortHistory {
          try await consume(Data(body.dropLast()))
          return
        }
      }
      try await consume(body)
    }
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    throws -> FileUploadResponse
  {
    uploadRequests.append(request)
    let url = try XCTUnwrap(request.url)
    XCTAssertEqual(url, Self.aliasURL)
    XCTAssertEqual(request.httpMethod, "PUT")
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"current\"")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(Self.older.count))
    XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
    XCTAssertNil(request.value(forHTTPHeaderField: "Destination"))
    XCTAssertNil(request.value(forHTTPHeaderField: "Overwrite"))
    XCTAssertEqual(try Data(contentsOf: source), Self.older)
    if scenario == .rejected {
      return FileUploadResponse(url: url, status: 412, receivedBytes: 0)
    }
    wrote = true
    if scenario == .lostReply { throw URLError(.networkConnectionLost) }
    return FileUploadResponse(url: url, status: 204, receivedBytes: 0, etag: "\"restored\"")
  }

  func observations() -> (uploads: Int, wrote: Bool, history: Int, readback: Int) {
    (
      uploadRequests.count, wrote,
      readRequests.filter { $0.httpMethod == "GET" && $0.url == Self.revisionURL }.count,
      readRequests.filter {
        $0.httpMethod == "GET" && $0.url == Self.fileURL
          && $0.value(forHTTPHeaderField: "If-Match") == "\"restored\""
      }.count
    )
  }
}

final class FileVersionRestoreTests: XCTestCase {
  func testReplacesOnlyThroughConditionedResourceIDAndVerifiesReadback() async throws {
    let fixture = VersionRestoreFixture(.success)
    let result = try await replace(using: fixture)
    XCTAssertEqual(result, .replaced)
    let observed = await fixture.observations()
    XCTAssertEqual(observed.uploads, 1)
    XCTAssertTrue(observed.wrote)
    XCTAssertEqual(observed.history, 1)
    XCTAssertEqual(observed.readback, 1)
  }

  func testIdenticalVersionDoesNotWrite() async throws {
    let fixture = VersionRestoreFixture(.identical)
    let result = try await replace(using: fixture)
    XCTAssertEqual(result, .alreadyCurrent)
    let observed = await fixture.observations()
    XCTAssertEqual(observed.uploads, 0)
    XCTAssertEqual(observed.history, 1)
  }

  func testRefusesZeroByteWeakOrUnknownVersionsAndInvalidDestinationIDs() async {
    typealias Fixture = VersionRestoreFixture
    let versions = [
      RemoteFileVersion(id: "version", modifiedAt: nil, size: 0, etag: "\"old\""),
      RemoteFileVersion(id: "version", modifiedAt: nil, size: 2, etag: "W/\"old\""),
      RemoteFileVersion(id: "version", modifiedAt: nil, size: nil, etag: "\"old\""),
      RemoteFileVersion(
        id: "version", modifiedAt: nil, size: PreviewFiles.maximumBytes + 1, etag: "\"old\""),
    ]
    let cases =
      versions.map { Fixture.listing(version: $0) } + [
        Fixture.listing(item: Fixture.file(id: "storage$other-space!file")),
        Fixture.listing(item: Fixture.file(id: "storage$space!space")),
        Fixture.listing(item: Fixture.file(id: "storage$space!file%2Fother")),
        Fixture.listing(item: Fixture.file(id: "legacy")),
        Fixture.listing(item: Fixture.file(permissions: "R")),
        Fixture.listing(item: Fixture.file(tag: "W/\"current\"")),
      ]
    for listing in cases {
      let fixture = Fixture(.success)
      do {
        _ = try await replace(using: fixture, listing: listing, version: listing.versions[0])
        XCTFail("An unbound choice was eligible for restore")
      } catch {
        XCTAssertEqual(error as? FileVersionRestoreError, .unsupported)
      }
      let observed = await fixture.observations()
      XCTAssertEqual(observed.uploads, 0)
      XCTAssertEqual(observed.history, 0)
    }
  }

  func testStaleOrTruncatedHistoryAndMissingAliasDoNotWrite() async {
    for scenario in [
      VersionRestoreFixture.Scenario.changedHistory, .shortHistory, .changedCurrent, .missingAlias,
    ] {
      let fixture = VersionRestoreFixture(scenario)
      do {
        _ = try await replace(using: fixture)
        XCTFail("Restore ignored a stale or incomplete source or destination")
      } catch {
        XCTAssertNotEqual(error as? FileVersionRestoreError, .outcomeUncertain)
      }
      let observed = await fixture.observations()
      XCTAssertEqual(observed.uploads, 0)
    }
  }

  func testAdmissionLostBeforeDispatchDoesNotWrite() async {
    let fixture = VersionRestoreFixture(.success)
    do {
      _ = try await replace(using: fixture, beforeWrite: { throw CancellationError() })
      XCTFail("Restore ignored revoked admission")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let observed = await fixture.observations()
    XCTAssertEqual(observed.uploads, 0)
  }

  func testServerPreconditionFailureDoesNotReplay() async {
    let fixture = VersionRestoreFixture(.rejected)
    do {
      _ = try await replace(using: fixture)
      XCTFail("Server declined the conditional request")
    } catch {
      XCTAssertEqual(error as? FileVersionRestoreError, .staleTarget)
    }
    let observed = await fixture.observations()
    XCTAssertEqual(observed.uploads, 1)
    XCTAssertFalse(observed.wrote)
  }

  func testLostReplyInvalidReadbackAndReplacedIdentityRemainUncertainWithoutReplay() async {
    for scenario in [
      VersionRestoreFixture.Scenario.lostReply, .wrongReadback, .changedReadbackIdentity,
    ] {
      let fixture = VersionRestoreFixture(scenario)
      do {
        _ = try await replace(using: fixture)
        XCTFail("Restore succeeded without verified readback")
      } catch {
        XCTAssertEqual(error as? FileVersionRestoreError, .outcomeUncertain)
      }
      let observed = await fixture.observations()
      XCTAssertEqual(observed.uploads, 1)
      XCTAssertTrue(observed.wrote)
    }
  }

  private func replace(
    using fixture: VersionRestoreFixture,
    listing: FileVersionListing = VersionRestoreFixture.listing(),
    version: RemoteFileVersion = VersionRestoreFixture.version,
    beforeWrite: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> FileVersionRestoreResult {
    try await FileVersionRestoreClient(account: VersionRestoreFixture.account, transport: fixture)
      .replace(
        with: version, from: listing, credential: VersionRestoreFixture.credential,
        beforeWrite: beforeWrite, requireCurrent: {})
  }
}
