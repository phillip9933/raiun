import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
final class BulkFileMutationTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private var source: BulkMutationFolder {
    .root(space("source"))
  }
  private var destination: BulkMutationFolder {
    .root(space("destination"))
  }
  private var authorization: AccessCredential { .bearer("synthetic") }

  func testSelectionAdmitsOrdinaryFoldersAndFilesButRejectsDuplicatesAndWeakVersions() throws {
    let file = item("a.txt")
    let folder = item("folder", folder: true)
    XCTAssertNoThrow(try OrdinaryBulkMutationPolicy.validate([file, folder], folder: source.url))
    for items in [
      [file, file], [item("weak.txt", tag: "W/\"v1\"")], [item("Private.vault", folder: true)],
      [item("nested.txt", parent: folder.url)],
      [item("outside.txt", parent: destination.url)],
      (0...OrdinaryBulkMutationPolicy.maximumCount).map { item("\($0).txt") },
    ] {
      XCTAssertThrowsError(try OrdinaryBulkMutationPolicy.validate(items, folder: source.url))
    }
  }

  func testConfirmedAndRefusedItemsReportedAndUncertainItemStopsBatch() async {
    let items = ["a", "b", "c", "d"].map { item($0) }
    var seen: [String] = []
    var progress: [Int] = []
    let result = await BulkFileMutationReport.run(
      items, requireCurrent: {},
      perform: { item in
        seen.append(item.id)
        switch item.id {
        case "a": return .completed
        case "b": return .refused
        default: return .uncertain
        }
      }, progress: { progress.append($0) })
    XCTAssertEqual(result.outcomes, [.completed, .refused, .uncertain, .notStarted])
    XCTAssertEqual(seen, ["a", "b", "c"])
    XCTAssertEqual(progress, [1, 2, 3])
  }

  func testCancellationAfterFirstItemLeavesTheRemainderUnstarted() async {
    let items = [item("a"), item("b")]
    let operation = Task {
      await BulkFileMutationReport.run(
        items, requireCurrent: {},
        perform: { item in
          XCTAssertEqual(item.id, "a")
          withUnsafeCurrentTask { $0?.cancel() }
          return .completed
        }, progress: { _ in })
    }
    let result = await operation.value
    XCTAssertEqual(result.outcomes, [.completed, .notStarted])
  }

  func testUncertainDispatchIsDifferentFromARefusedOrUnsentRequest() {
    XCTAssertEqual(BulkFileMutationOutcome.rejected(CloudError.network, submitted: false), .refused)
    XCTAssertEqual(
      BulkFileMutationOutcome.rejected(CloudError.http(412), submitted: true), .refused)
    XCTAssertEqual(
      BulkFileMutationOutcome.rejected(CloudError.http(207), submitted: true), .uncertain)
    XCTAssertEqual(
      BulkFileMutationOutcome.rejected(CloudError.http(500), submitted: true), .uncertain)
    XCTAssertEqual(
      BulkFileMutationOutcome.rejected(CancellationError(), submitted: true), .uncertain)
  }

  func testCopyAndMoveUseExactConditionalNoOverwriteRequests() async throws {
    for operation in [BulkFileOperation.copy, .move] {
      let file = item("hello.txt")
      let target = destination.url.appendingPathComponent(file.name)
      let transport = FixtureTransport([
        xml([entry(source)]), xml([entry(source), entry(file)]),
        xml([entry(destination)]), xml([entry(destination)]),
        xml([entry(file)]), xml([entry(destination)]), HTTPResponse(status: 201, body: Data()),
      ])
      try await client(transport).applyBulkFileMutation(
        file, source: source, destination: destination, placement: target, operation: operation,
        credential: authorization)
      let requests = await transport.writes()
      XCTAssertEqual(requests.count, 1)
      XCTAssertEqual(requests.first?.httpMethod, operation == .copy ? "COPY" : "MOVE")
      XCTAssertEqual(requests.first?.url, file.url)
      XCTAssertEqual(
        requests.first?.value(forHTTPHeaderField: "Destination"), target.absoluteString)
      XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "If-Match"), file.etag)
      XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Overwrite"), "F")
    }
  }

  func testSourceReplacementDestinationReplacementAndCollisionNeverWrite() async throws {
    let file = item("hello.txt")
    let target = destination.url.appendingPathComponent(file.name)
    let occupied = item("hello.txt", parent: destination.url, id: "occupied")
    let changed = item("hello.txt", id: "replacement")
    let newParent = BulkMutationFolder(
      space: destination.space, url: destination.url, itemID: "replaced")
    let plans = [
      [xml([entry(source)]), xml([entry(source), entry(changed)])],
      [
        xml([entry(source)]), xml([entry(source), entry(file)]),
        xml([entry(newParent)]),
      ],
      [
        xml([entry(source)]), xml([entry(source), entry(file)]),
        xml([entry(destination)]), xml([entry(destination), entry(occupied)]),
      ],
    ]
    for responses in plans {
      let transport = FixtureTransport(responses)
      do {
        try await client(transport).applyBulkFileMutation(
          file, source: source, destination: destination, placement: target, operation: .move,
          credential: authorization)
        XCTFail("An unverified item or occupied destination was admitted")
      } catch { XCTAssertTrue(error is CloudError) }
      let writes = await transport.writes()
      XCTAssertTrue(writes.isEmpty)
    }
  }

  func testDeleteFolderInspectsAllDescendantsBeforeConditionalWrite() async throws {
    let folder = item("folder", folder: true)
    let nested = item("nested", parent: folder.url, folder: true)
    let child = item("child.txt", parent: nested.url)
    let transport = FixtureTransport([
      xml([entry(source)]), xml([entry(source), entry(folder)]),
      xml([entry(folder), entry(nested)]), xml([entry(nested), entry(child)]),
      xml([entry(folder)]), HTTPResponse(status: 204, body: Data()),
    ])
    try await delete(folder, transport)
    let writes = await transport.writes()
    XCTAssertEqual(writes.count, 1)
    XCTAssertEqual(writes.first?.httpMethod, "DELETE")
    XCTAssertEqual(writes.first?.url, folder.url)
    XCTAssertEqual(writes.first?.value(forHTTPHeaderField: "If-Match"), folder.etag)
  }

  func testDeleteDoesNotTouchEncryptedIncompleteOrAliasedFolderTrees() async throws {
    let folder = item("folder", folder: true)
    let nested = item("nested", parent: folder.url, folder: true)
    let encrypted = item("hidden.vault", parent: nested.url, folder: true)
    let alias = item("alias.txt", parent: nested.url, id: folder.id)
    let listing = [
      xml([entry(nested), entry(encrypted)]),
      xml([entry(nested)], more: true),
      xml([entry(nested), entry(alias)]),
    ]
    for response in listing {
      let transport = FixtureTransport([
        xml([entry(source)]), xml([entry(source), entry(folder)]),
        xml([entry(folder), entry(nested)]), response,
      ])
      do {
        try await delete(folder, transport)
        XCTFail("An unverified descendant tree was admitted")
      } catch {
        XCTAssertTrue(error is CloudError || error is OrdinaryPlacementError)
      }
      let writes = await transport.writes()
      XCTAssertTrue(writes.isEmpty)
    }
  }

  private func delete(_ folder: CloudItem, _ transport: FixtureTransport) async throws {
    try await client(transport).applyBulkFileMutation(
      folder, source: source, destination: nil, placement: nil, operation: .delete,
      credential: authorization)
  }

  private func space(_ name: String) -> CloudSpace {
    CloudSpace(
      id: name, name: name,
      davRoot: server.appendingPathComponent("dav/spaces/\(name)", isDirectory: true),
      rootItemID: "\(name)-root")
  }

  private func item(
    _ name: String, parent: URL? = nil, folder: Bool = false, id: String? = nil,
    tag: String = "\"v1\""
  ) -> CloudItem {
    CloudItem(
      id: id ?? name, name: name,
      url: (parent ?? source.url).appendingPathComponent(name, isDirectory: folder),
      isFolder: folder, size: folder ? nil : 1, modifiedAt: nil, etag: tag)
  }

  private func client(_ transport: FixtureTransport) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(id: "synthetic", server: server, displayName: "Test"),
      transport: transport)
  }

  private func entry(_ folder: BulkMutationFolder) -> String {
    entry(
      CloudItem(
        id: folder.itemID, name: folder.url.lastPathComponent, url: folder.url,
        isFolder: true, size: nil, modifiedAt: nil, etag: "\"v1\""))
  }

  private func entry(_ item: CloudItem) -> String {
    """
    <d:response><d:href>\(item.url.absoluteString)</d:href><d:propstat><d:prop>
    <d:resourcetype>\(item.isFolder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontenttype>application/octet-stream</d:getcontenttype><v:integrity-id/>
    <d:getcontentlength>1</d:getcontentlength><oc:fileid>\(item.id)</oc:fileid>
    <d:getetag>\(item.etag ?? "")</d:getetag></d:prop>
    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  private func xml(_ entries: [String], more: Bool = false) -> HTTPResponse {
    let body = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(entries.joined())
      </d:multistatus>
      """
    return HTTPResponse(
      status: 207, body: Data(body.utf8), link: more ? "<next>; rel=\"next\"" : nil)
  }
}

private actor FixtureTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var mutations: [URLRequest] = []

  init(_ responses: [HTTPResponse]) {
    self.responses = responses
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    if request.httpMethod != "PROPFIND" { mutations.append(request) }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func writes() -> [URLRequest] { mutations }
}
