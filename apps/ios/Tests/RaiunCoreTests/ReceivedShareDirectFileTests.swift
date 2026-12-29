import Foundation
import XCTest

@testable import RaiunCore

final class ReceivedShareDirectFileTests: XCTestCase {
  private let account = SearchFixtures.account
  private let credential = SearchFixtures.credential
  private let remoteID = "storage$work!report"
  private let rootID = "storage$work!work"
  private let parentID = "storage$work!folder"
  private let grant = "share-storage$share-space!grant"
  private let mime = "text/plain"
  private let tag = #""current""#
  private let body = Data("hello world\n".utf8)

  private var shares: URL {
    account.server.appendingPathComponent("graph/v1beta1/me/drive/sharedWithMe")
  }
  private var graph: URL {
    var parts = URLComponents(
      url: account.server.appendingPathComponent("graph/v1.0/drives"),
      resolvingAgainstBaseURL: false)!
    parts.percentEncodedPath += "/\(rootID)/items/\(remoteID)"
    parts.queryItems = [
      URLQueryItem(name: "$select", value: "@libre.graph.permissions.actions.allowedValues")
    ]
    return parts.url!
  }
  private var root: URL { account.server.appendingPathComponent("dav/spaces/storage$work") }
  private var parent: URL { root.appendingPathComponent("Reports") }
  private var file: URL { parent.appendingPathComponent("Report.txt") }

  func testDirectReadUsesExactGrantMetadataAndBoundedBodyWithoutListingSiblings() async throws {
    let selection = try await selected()
    XCTAssertTrue(selection.canPrepareDirectFile)
    let metadata = SearchFixtureTransport(proof() + proof() + proof())
    let download = DirectShareBodyFixture(metadata: self.downloadMetadata(), bytes: body)
    let client = ReceivedSharesClient(
      account: account, transport: metadata, downloadTransport: download)
    let handle = try await client.prepareDirectFile(selection, credential: credential) {}
    XCTAssertEqual(handle.name, "Report.txt")
    XCTAssertEqual(handle.size, 12)
    XCTAssertTrue(handle.canOpenText)
    let result = try await client.readFileCopy(handle, in: selection, credential: credential) {}
    XCTAssertEqual(result, body)
    XCTAssertEqual(try handle.decodeTextPreview(result), "hello world\n")
    let requests = await metadata.recorded()
    XCTAssertEqual(
      requests.map(\.url),
      [shares, graph, root, parent, file] + [shares, graph, root, parent, file] + [
        shares, graph, root, parent, file,
      ])
    let dav = requests.filter { $0.httpMethod == "PROPFIND" }
    XCTAssertEqual(dav.count, 9)
    XCTAssertTrue(dav.allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "0" })
    let get = await download.request
    XCTAssertEqual(get?.url, file)
    XCTAssertEqual(get?.value(forHTTPHeaderField: "If-Match"), tag)
    XCTAssertEqual(get?.httpMethod, "GET")
  }

  func testDirectFileRejectsMissingPermissionAndChangedGraphIdentityBeforeDAV() async throws {
    let selection = try await selected()
    let cases: [(HTTPResponse, ReceivedShareTransferError)] = [
      (graphMetadata(granted: false), .permissionDenied),
      (graphMetadata(id: "storage$work!other"), .changed),
      (graphMetadata(drive: "storage$other"), .changed),
    ]
    for (wire, expected) in cases {
      let transport = SearchFixtureTransport([inventory(), wire])
      do {
        _ = try await ReceivedSharesClient(account: account, transport: transport)
          .prepareDirectFile(selection, credential: credential) {}
        XCTFail("A direct file was admitted without its original permission and identity")
      } catch { XCTAssertEqual(error as? ReceivedShareTransferError, expected) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph])
    }
  }

  func testDirectImageAndPDFEligibilityUsesVerifiedNameTypeAndSize() async throws {
    let selection = try await selected()
    for (name, mediaType, length, image, pdf) in [
      ("Photo.jpg", "image/jpeg", 24, true, false),
      ("Photo.png", "image/png", ReceivedShareImageExpectation.maximumBytes + 1, false, false),
      ("Report.pdf", "application/pdf", 24, false, true),
      ("Report.bin", "application/pdf", 24, false, false),
    ] {
      let target = parent.appendingPathComponent(name)
      let alias = account.server.appendingPathComponent("dav/spaces").appendingPathComponent(
        remoteID)
      let metadata = SearchFixtureTransport([
        inventory(),
        graphMetadata(
          advertised: alias.absoluteString, name: name, mediaType: mediaType, length: length),
        dav(root, id: rootID, folder: true), dav(parent, id: parentID, folder: true),
        dav(target, id: remoteID, folder: false, tag: tag, mediaType: mediaType, length: length),
      ])
      let handle = try await ReceivedSharesClient(account: account, transport: metadata)
        .prepareDirectFile(selection, credential: credential) {}
      XCTAssertEqual(handle.canOpenImage, image)
      XCTAssertEqual(handle.canOpenPDF, pdf)
      XCTAssertFalse(handle.canOpenText)
      let last = await metadata.recorded().last
      XCTAssertEqual(last?.url, target)
    }
  }

  func testUnprovenOrdinaryAncestryDoesNotAdmitDirectFiles() async throws {
    let selection = try await selected()
    for (reply, isVault) in [
      (dav(parent, id: parentID, folder: true, marker: "vault-proof"), true),
      (HTTPResponse(status: 403, body: Data(), url: parent), false),
    ] {
      let transport = SearchFixtureTransport([
        inventory(), graphMetadata(), dav(root, id: rootID, folder: true), reply,
      ])
      do {
        _ = try await ReceivedSharesClient(account: account, transport: transport)
          .prepareDirectFile(selection, credential: credential) {}
        XCTFail("Unverified ancestry admitted the file")
      } catch {
        if isVault {
          XCTAssertEqual(error as? CloudError, .vaultUnsupported)
        } else {
          XCTAssertEqual(error as? ReceivedShareTransferError, .ancestorUnverified)
        }
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph, root, parent])
    }
  }

  func testMisboundDAVHintsStopBeforeMetadataOrBodyOutsideThePath() async throws {
    let selection = try await selected()
    for advertised in [
      "https://other.example.test/dav/spaces/storage$work/Reports/Report.txt",
      root.appendingPathComponent("Other.txt").absoluteString,
      parent.appendingPathComponent("Sibling.txt").absoluteString,
    ] {
      let transport = SearchFixtureTransport([inventory(), graphMetadata(advertised: advertised)])
      do {
        _ = try await ReceivedSharesClient(account: account, transport: transport)
          .prepareDirectFile(selection, credential: credential) {}
        XCTFail("The Graph hint escaped the exact resource")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph])
    }
  }

  func testRemovedGrantAfterBodyNeverPublishesTheCopy() async throws {
    let selection = try await selected()
    let metadata = SearchFixtureTransport(proof() + proof() + [json(["value": []], url: shares)])
    let download = DirectShareBodyFixture(metadata: self.downloadMetadata(), bytes: body)
    let client = ReceivedSharesClient(
      account: account, transport: metadata, downloadTransport: download)
    let handle = try await client.prepareDirectFile(selection, credential: credential) {}
    do {
      _ = try await client.readFileCopy(handle, in: selection, credential: credential) {}
      XCTFail("The previously received body should not survive revocation")
    } catch { XCTAssertEqual(error as? CloudError, .http(404)) }
    let received = await download.didDeliver
    XCTAssertTrue(received)
  }

  func testChangedRevisionOrParentAfterReviewIsWithheldBeforeReadingBytes() async throws {
    let selection = try await selected()
    let replacementParent = "storage$work!new-parent"
    for revision in [true, false] {
      let updated = revision ? proof(tag: #""updated""#) : proof(parentID: replacementParent)
      let metadata = SearchFixtureTransport(proof() + updated)
      let download = DirectShareBodyFixture(metadata: self.downloadMetadata(), bytes: body)
      let client = ReceivedSharesClient(
        account: account, transport: metadata, downloadTransport: download)
      let handle = try await client.prepareDirectFile(selection, credential: credential) {}
      do {
        _ = try await client.readFileCopy(handle, in: selection, credential: credential) {}
        XCTFail("A changed version or enclosing folder was read")
      } catch { XCTAssertEqual(error as? ReceivedShareTransferError, .changed) }
      let requested = await download.request
      XCTAssertNil(requested)
    }
  }

  func testDirectBodyRefusesReplacementResourceID() async throws {
    let selection = try await selected()
    let metadata = SearchFixtureTransport(proof() + proof())
    let download = DirectShareBodyFixture(
      metadata: self.downloadMetadata(id: "storage$work!other"), bytes: body)
    let client = ReceivedSharesClient(
      account: account, transport: metadata, downloadTransport: download)
    let handle = try await client.prepareDirectFile(selection, credential: credential) {}
    do {
      _ = try await client.readFileCopy(handle, in: selection, credential: credential) {}
      XCTFail("A body with a replaced resource identity should be refused")
    } catch { XCTAssertEqual(error as? FileDownloadError, .invalidResponse) }
    let delivered = await download.didDeliver
    XCTAssertFalse(delivered)
  }

  private func selected() async throws -> ReceivedShare {
    let client = ReceivedSharesClient(
      account: account, transport: SearchFixtureTransport([inventory()]))
    let rows = try await client.list(credential: credential)
    return try XCTUnwrap(rows.first)
  }

  private func proof(tag: String? = nil, parentID: String? = nil) -> [HTTPResponse] {
    [
      inventory(), graphMetadata(tag: tag, parentID: parentID), dav(root, id: rootID, folder: true),
      dav(parent, id: parentID ?? self.parentID, folder: true),
      dav(file, id: remoteID, folder: false, tag: tag ?? self.tag),
    ]
  }

  private func inventory() -> HTTPResponse {
    json(
      [
        "value": [
          [
            "id": grant, "name": "Received report", "file": [String: String](),
            "remoteItem": [
              "id": remoteID, "file": [String: String](), "parentReference": ["driveId": rootID],
            ],
          ]
        ]
      ], url: shares)
  }

  private func graphMetadata(
    id: String? = nil, drive: String = "storage$work", granted: Bool = true, tag: String? = nil,
    parentID: String? = nil, advertised: String? = nil, name: String = "Report.txt",
    mediaType: String? = nil, length: Int = 12
  ) -> HTTPResponse {
    var object: [String: Any] = [
      "id": id ?? remoteID, "name": name, "size": length, "eTag": tag ?? self.tag,
      "file": ["mimeType": mediaType ?? mime],
      "parentReference": ["id": parentID ?? self.parentID, "driveId": drive, "path": "/Reports"],
      "@libre.graph.permissions.actions.allowedValues": granted
        ? ["libre.graph/driveItem/content/read"] : [],
    ]
    object["webDavUrl"] = advertised
    return json(object, url: graph)
  }

  private func json(_ object: [String: Any], url: URL) -> HTTPResponse {
    HTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: object), url: url)
  }

  private func dav(
    _ url: URL, id: String, folder: Bool, marker: String? = nil, tag: String? = nil,
    mediaType: String? = nil, length: Int = 12
  ) -> HTTPResponse {
    let type = folder ? "<d:collection/>" : ""
    let etag = tag.map { "<d:getetag>\($0)</d:getetag>" } ?? ""
    let integrity = marker.map { "<v:integrity-id>\($0)</v:integrity-id>" } ?? ""
    let missing =
      marker == nil
      ? """
      <d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
      """ : ""
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      <d:response><d:href>\(url.path)</d:href><d:propstat><d:prop>
      <d:resourcetype>\(type)</d:resourcetype><oc:fileid>\(id)</oc:fileid>
      <d:getcontentlength>\(length)</d:getcontentlength><d:getcontenttype>\(mediaType ?? mime)</d:getcontenttype>
      \(etag)\(integrity)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      \(missing)</d:response></d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(xml.utf8), url: url)
  }

  private func downloadMetadata(id: String? = nil) -> FileDownloadMetadata {
    FileDownloadMetadata(
      url: file, status: 200,
      headers: [
        "OC-FileId": id ?? remoteID,
        "ETag": tag, "Content-Type": mime, "Content-Length": "12",
      ])
  }
}

private actor DirectShareBodyFixture: FileDownloadTransport {
  let metadata: FileDownloadMetadata
  let bytes: Data
  private(set) var request: URLRequest?
  private(set) var didDeliver = false

  init(metadata: FileDownloadMetadata, bytes: Data) {
    self.metadata = metadata
    self.bytes = bytes
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    self.request = request
    try await validate(metadata)
    try await consume(bytes)
    didDeliver = true
  }
}
