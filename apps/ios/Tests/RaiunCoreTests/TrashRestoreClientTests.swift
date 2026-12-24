import Foundation
import XCTest

@testable import RaiunCore

final class TrashRestoreClientTests: XCTestCase {
  func testUniqueNameRestoreUsesOneMoveAndPreservesTheOriginalState() async throws {
    for occupied in [false, true] {
      let server = RestoreFixture(originalOccupied: occupied)
      let client = makeClient(server)
      let captured = try capture()
      let entry = try XCTUnwrap(captured.entries.first)
      XCTAssertTrue(TrashRestoreClient.canOffer(entry))
      XCTAssertEqual(entry.encryption, .unknown)
      let offer = try await client.prepareUniqueName(
        entry, from: captured, credential: TrashFixtures.credential, requireCurrent: {})
      XCTAssertEqual(offer.entryID, entry.id)
      XCTAssertTrue(offer.filename.hasPrefix("report-"))
      XCTAssertTrue(offer.filename.hasSuffix(".pdf"))
      XCTAssertEqual(
        TrashEndpoint.exactPath(offer.folder), TrashEndpoint.exactPath(RestoreFixture.folder))

      let restored = try await client.restore(
        offer, credential: TrashFixtures.credential,
        beforeMove: { await server.beforeMove() }, requireCurrent: {})
      let destination = RestoreFixture.folder.appendingPathComponent(offer.filename)
      XCTAssertEqual(restored.item.url, destination)
      XCTAssertEqual(restored.item.id, "restored")
      XCTAssertEqual(restored.entryID, entry.id)
      let requests = await server.requests
      let move = try XCTUnwrap(requests.firstIndex(where: { $0.httpMethod == "MOVE" }))
      let dispatches = await server.dispatches
      XCTAssertEqual(dispatches, [move])
      XCTAssertEqual(requests.filter { $0.httpMethod == "MOVE" }.count, 1)
      XCTAssertEqual(requests[move].url?.path, TrashFixtures.bin + "/trash-id")
      XCTAssertEqual(
        requests[move].value(forHTTPHeaderField: "Destination"), destination.absoluteString)
      XCTAssertEqual(requests[move].value(forHTTPHeaderField: "Overwrite"), "F")
      XCTAssertFalse(requests[move].httpShouldHandleCookies)
      XCTAssertFalse(requests[..<move].contains(where: { $0.url == destination }))
      XCTAssertTrue(
        requests.allSatisfy {
          $0.httpMethod != "GET" || $0.url?.path == "/install/graph/v1.0/me/drives"
        })
      do {
        _ = try await client.restore(
          offer, credential: TrashFixtures.credential, requireCurrent: {})
        XCTFail("A second invocation must not reuse the reviewed MOVE")
      } catch let error as TrashRestoreError {
        XCTAssertEqual(error, .staleTarget)
      }
      let afterReplay = await server.requests
      XCTAssertEqual(afterReplay.count, requests.count)
    }
  }

  func testUnprovedAndSuspectTrashRowsCannotPrepareAWrite() async throws {
    let server = RestoreFixture()
    let client = makeClient(server)
    let metadata = RestoreFixture.metadata
    for row in [
      TrashFixtures.row(),
      TrashFixtures.row(metadata: metadata, name: nil),
      TrashFixtures.row(metadata: metadata, path: "/Documents/other.pdf"),
      TrashFixtures.row(metadata: metadata, path: "/Documents/report.pdf/"),
      TrashFixtures.row(metadata: metadata, name: ".note.pdf", path: "/Documents/.note.pdf"),
      TrashFixtures.row(metadata: metadata, path: "/Documents/.private/report.pdf"),
      TrashFixtures.row(metadata: metadata, path: "/Documents.vault/report.pdf"),
      TrashFixtures.row(metadata: metadata, name: "note", path: "/Documents/note"),
      TrashFixtures.row(metadata: metadata + "<v:integrity-id>opaque</v:integrity-id>"),
      TrashFixtures.row(
        metadata: metadata + "<d:getcontenttype>httpd/unix-symlink</d:getcontenttype>"),
    ] {
      let listing = try capture(row)
      let entry = try XCTUnwrap(listing.entries.first)
      XCTAssertFalse(TrashRestoreClient.canOffer(entry))
      do {
        _ = try await client.prepareUniqueName(
          entry, from: listing, credential: TrashFixtures.credential, requireCurrent: {})
        XCTFail("An ineligible trash row received a restore offer")
      } catch let error as TrashRestoreError {
        XCTAssertEqual(error, .unverifiedFile)
      }
    }
    let requests = await server.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testChangedParentsOriginalsTrashAndNewNameStopBeforeMove() async throws {
    for (fault, expected) in [
      (RestoreFixture.Fault.parentChanged, TrashRestoreError.staleTarget),
      (.originalChanged, .staleTarget), (.trashChanged, .staleTarget),
      (.chosenNameOccupied, .destinationOccupied),
    ] {
      let server = RestoreFixture(originalOccupied: true)
      let client = makeClient(server)
      let listing = try capture()
      let offer = try await client.prepareUniqueName(
        XCTUnwrap(listing.entries.first), from: listing, credential: TrashFixtures.credential,
        requireCurrent: {})
      await server.arm(fault, alternative: offer.filename)
      do {
        _ = try await client.restore(
          offer, credential: TrashFixtures.credential, requireCurrent: {})
        XCTFail("A stale restore review must stop before MOVE")
      } catch let error as TrashRestoreError {
        XCTAssertEqual(error, expected)
      }
      let requests = await server.requests
      XCTAssertFalse(requests.contains { $0.httpMethod == "MOVE" })
    }
  }

  func testFailedAcknowledgementsAndPostconditionsNeverReportSuccessOrReplay() async throws {
    for fault in [
      RestoreFixture.Fault.redirect, .missingFileID, .wrongFileID, .lostReply,
      .originalChangedAfterMove, .wrongRestoredTag, .trashRemains,
    ] {
      let server = RestoreFixture(originalOccupied: true)
      let client = makeClient(server)
      let listing = try capture()
      let offer = try await client.prepareUniqueName(
        XCTUnwrap(listing.entries.first), from: listing, credential: TrashFixtures.credential,
        requireCurrent: {})
      await server.arm(fault, alternative: offer.filename)
      do {
        _ = try await client.restore(
          offer, credential: TrashFixtures.credential, requireCurrent: {})
        XCTFail("Uncertain restore reported success")
      } catch let error as TrashRestoreError {
        XCTAssertEqual(error, .outcomeUncertain)
      }
      let requests = await server.requests
      XCTAssertEqual(requests.filter { $0.httpMethod == "MOVE" }.count, 1)
      XCTAssertTrue(requests.allSatisfy { $0.url?.host == TrashFixtures.account.server.host })
    }
  }

  func testAdmissionIsRecheckedAfterDispatchCallbackBeforeMove() async throws {
    let server = RestoreFixture()
    let client = makeClient(server)
    let listing = try capture()
    let offer = try await client.prepareUniqueName(
      XCTUnwrap(listing.entries.first), from: listing, credential: TrashFixtures.credential,
      requireCurrent: {})
    do {
      _ = try await client.restore(
        offer, credential: TrashFixtures.credential,
        beforeMove: { await server.beforeMove(revoke: true) },
        requireCurrent: { try await server.requireCurrent() })
      XCTFail("Revocation before action dispatch admitted a write")
    } catch is CancellationError {}
    let requests = await server.requests
    let dispatches = await server.dispatches
    XCTAssertFalse(requests.contains { $0.httpMethod == "MOVE" })
    XCTAssertEqual(dispatches, [requests.count])
  }

  private func makeClient(_ fixture: RestoreFixture) -> TrashRestoreClient {
    TrashRestoreClient(
      account: TrashFixtures.account, metadataTransport: fixture, actionTransport: fixture)
  }

  private func capture(_ row: String = RestoreFixture.trashRow) throws -> TrashListing {
    TrashListing(
      accountID: TrashFixtures.account.id, space: TrashFixtures.space,
      entries: try TrashFixtures.parse([TrashFixtures.selfRow, row]))
  }
}

private actor RestoreFixture: HTTPTransport, TrashRestoreActionTransport {
  enum Fault {
    case none, parentChanged, originalChanged, trashChanged, chosenNameOccupied
    case redirect, missingFileID, wrongFileID, lostReply, originalChangedAfterMove
    case wrongRestoredTag, trashRemains
  }

  static let folder = TrashFixtures.space.davRoot.appendingPathComponent("Documents")
  static let metadata =
    "<d:getcontentlength>42</d:getcontentlength>"
    + "<oc:trashbin-delete-datetime>Tue, 08 Sep 2026 10:15:30 +0000</oc:trashbin-delete-datetime>"
  static let trashRow = TrashFixtures.row(metadata: metadata)
  private let originalOccupied: Bool
  private var fault = Fault.none
  private var alternative: String?
  private var restored: URL?
  private var revoked = false
  private(set) var dispatches: [Int] = []
  private(set) var requests: [URLRequest] = []

  init(originalOccupied: Bool = false) { self.originalOccupied = originalOccupied }

  func arm(_ fault: Fault, alternative: String) {
    self.fault = fault
    self.alternative = alternative
  }

  func beforeMove(revoke: Bool = false) {
    dispatches.append(requests.count)
    revoked = revoke
  }

  func requireCurrent() throws {
    if revoked { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard let url = request.url else { throw CloudError.invalidEndpoint }
    if request.httpMethod == "GET", url.path == "/install/graph/v1.0/me/drives" {
      let graph =
        #"{"value":[{"id":"graph-drive$root","name":"Personal","driveType":"personal","root":{"id":"root-id","webDavUrl":"\#(TrashFixtures.space.davRoot)"}}]}"#
      return HTTPResponse(status: 200, body: Data(graph.utf8), url: url)
    }
    guard request.httpMethod == "PROPFIND" else { throw CloudError.invalidResponse }
    if url.path == TrashFixtures.bin {
      var rows = [TrashFixtures.selfRow]
      if restored == nil || fault == .trashRemains {
        rows.append(
          fault == .trashChanged
            ? TrashFixtures.row(
              metadata: Self.metadata + "<oc:size>1</oc:size>", name: "other.pdf",
              path: "/Documents/other.pdf") : Self.trashRow)
      }
      return HTTPResponse(status: 207, body: TrashFixtures.document(rows), url: url)
    }
    let rows: [String]
    let depth = request.value(forHTTPHeaderField: "Depth")
    let directoryID = fault == .parentChanged ? "replacement" : "documents"
    if url.path == TrashFixtures.space.davRoot.path {
      rows =
        [row(url, id: "root-id", folder: true)]
        + (depth == "1" ? [row(Self.folder, id: directoryID, folder: true)] : [])
    } else if url.path == Self.folder.path {
      rows = [row(url, id: directoryID, folder: true)] + (depth == "1" ? contents() : [])
    } else if let restored, url == restored {
      rows = [row(url, id: "restored", etag: fault == .wrongRestoredTag ? "newer" : "moved")]
    } else {
      throw CloudError.invalidResponse
    }
    return HTTPResponse(status: 207, body: TrashFixtures.document(rows), url: url)
  }

  private func contents() -> [String] {
    var children: [String] = []
    if originalOccupied {
      let changed =
        fault == .originalChanged || (restored != nil && fault == .originalChangedAfterMove)
      children.append(
        row(
          Self.folder.appendingPathComponent("report.pdf"), id: "existing",
          etag: changed ? "changed" : "original"))
    }
    if let restored {
      children.append(
        row(restored, id: "restored", etag: fault == .wrongRestoredTag ? "newer" : "moved"))
    } else if fault == .chosenNameOccupied, let alternative {
      children.append(row(Self.folder.appendingPathComponent(alternative), id: "occupation"))
    }
    return children
  }

  func move(_ request: URLRequest) throws -> TrashRestoreMoveResponse {
    requests.append(request)
    guard let source = request.url,
      let rawTarget = request.value(forHTTPHeaderField: "Destination"),
      let target = URL(string: rawTarget)
    else { throw CloudError.invalidEndpoint }
    if fault == .redirect {
      return TrashRestoreMoveResponse(
        url: source, status: 302, fileID: nil, etag: nil, isEmpty: false)
    }
    restored = target
    if fault == .lostReply { throw CloudError.network }
    let fileID = fault == .missingFileID ? nil : (fault == .wrongFileID ? "other" : "restored")
    return TrashRestoreMoveResponse(
      url: source, status: 201, fileID: fileID, etag: "\"moved\"", isEmpty: true)
  }

  private func row(_ url: URL, id: String, folder: Bool = false, etag: String = "file") -> String {
    let type = folder ? "<d:collection/>" : ""
    let length = folder ? "" : "<d:getcontentlength>42</d:getcontentlength>"
    return """
      <d:response><d:href>\(url.path)\(folder ? "/" : "")</d:href><d:propstat><d:prop>\
      <d:resourcetype>\(type)</d:resourcetype><oc:fileid>\(id)</oc:fileid>\
      <d:getcontenttype/><v:integrity-id/><d:getetag>"\(etag)"</d:getetag>\(length)\
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
  }
}
