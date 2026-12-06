import Foundation
import XCTest

@testable import RaiunCore

private actor ItemSharingTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private var requests: [URLRequest] = []
  private var bounds: [Int] = []
  private let cancelAt: Int?

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
  func limits() -> [Int] { bounds }
}

final class ItemSharingClientTests: XCTestCase {
  private let fixture = ItemSharingFixtures.self

  func testInspectionHydratesBeforeResourceScopedReadAndPreservesOpaqueQueryEncoding() async throws
  {
    let item = fixture.item(id: "storage$id!/A+B & ?#=%2F")
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([
        fixture.rootRow(), fixture.row(item.url, id: item.id, name: "Fresh name.txt"),
      ]),
      fixture.ocs([fixture.share(id: "42", source: item.id)]),
    ])
    let result = try await ItemSharingClient(account: fixture.account, transport: transport)
      .inspect(item, in: fixture.space, credential: fixture.credential)
    XCTAssertEqual(result.accountID, fixture.account.id)
    XCTAssertEqual(result.server, fixture.server)
    XCTAssertEqual(result.item.id, item.id)
    XCTAssertEqual(result.item.name, "Fresh name.txt")
    XCTAssertEqual(result.item.etag, "\"current\"")
    XCTAssertEqual(result.space, fixture.space)
    XCTAssertEqual(result.rows.count, 1)
    XCTAssertEqual(result.rows.first?.association, .inspectedResource)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "GET"])
    let last = try XCTUnwrap(requests.last)
    let parts = try XCTUnwrap(
      URLComponents(url: try XCTUnwrap(last.url), resolvingAgainstBaseURL: false))
    XCTAssertEqual(parts.path, "/ocs/v2.php/apps/files_sharing/api/v1/shares")
    XCTAssertEqual(parts.queryItems?.map(\.name), ["format", "space"])
    XCTAssertEqual(parts.queryItems?.last?.value, item.id)
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
    XCTAssertTrue(parts.percentEncodedQuery?.contains("%252F") == true)
    XCTAssertFalse(parts.percentEncodedQuery?.contains("+") == true)
    XCTAssertFalse(
      parts.queryItems?.contains { ["path", "shared_with_me", "subfiles"].contains($0.name) }
        == true)
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token"
      })
    for request in [requests[0], last] {
      XCTAssertNil(request.httpBody)
      XCTAssertEqual(request.value(forHTTPHeaderField: "OCS-APIRequest"), "true")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
      XCTAssertNotNil(UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? ""))
    }
    let limits = await transport.limits()
    XCTAssertEqual(limits.first, 1_024 * 1_024)
    XCTAssertEqual(limits.last, 4 * 1_024 * 1_024)
  }

  func testOrdinaryFolderCanBeInspectedWithoutAFileOnlyMutationRule() async throws {
    let item = fixture.item(folder: true)
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([fixture.rootRow(), fixture.row(item.url, id: item.id, folder: true)]),
      fixture.ocs([]),
    ])
    let result = try await ItemSharingClient(account: fixture.account, transport: transport)
      .inspect(item, in: fixture.space, credential: fixture.credential)
    XCTAssertTrue(result.item.isFolder)
    XCTAssertTrue(result.rows.isEmpty)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 4)
  }

  func testUnsupportedCapabilityStopsBeforeSpaceOrShareDiscovery() async throws {
    let transport = ItemSharingTransport([fixture.capability(["api_enabled": false])])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: transport)
        .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
      XCTFail("Sharing cannot be discovered by trying a write or unsupported share request.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .unsupported)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testEncryptedForeignAndSpaceRootInputsNeverRequestCapabilities() async throws {
    let cases = [
      fixture.item(encrypted: true),
      fixture.item(url: URL(string: "https://other.example.test/dav/spaces/storage/Plan.txt")!),
      fixture.item(url: fixture.space.davRoot, folder: true),
      fixture.item(url: fixture.space.davRoot.appendingPathComponent("Secret.vault/Plan.txt")),
    ]
    for item in cases {
      let transport = ItemSharingTransport([])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(item, in: fixture.space, credential: fixture.credential)
        XCTFail("An unadmitted item started sharing inspection.")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testChangedIdentityAndEncryptedAncestorStopBeforeFetchingShares() async throws {
    let ordinary = fixture.item()
    let folder = fixture.space.davRoot.appendingPathComponent("Private", isDirectory: true)
    let nested = fixture.item(url: folder.appendingPathComponent("Plan.txt"))
    let cases = [
      (ordinary, fixture.row(ordinary.url, id: "replacement")),
      (ordinary, fixture.row(ordinary.url, id: ordinary.id, encrypted: true)),
      (nested, fixture.row(folder, id: "folder", folder: true, encrypted: true)),
    ]
    for (item, contents) in cases {
      let transport = ItemSharingTransport([
        fixture.capability(), fixture.discovery(), fixture.listing([fixture.rootRow(), contents]),
      ])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(item, in: fixture.space, credential: fixture.credential)
        XCTFail("A stale or encrypted identity reached item-sharing metadata.")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .staleResource)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND"])
    }
  }

  func testHTTPAndOCSFailuresAreRedactedAndNeverRetried() async throws {
    for status in [302, 401, 403, 500] {
      let transport = ItemSharingTransport([
        fixture.capability(), fixture.discovery(),
        fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
        HTTPResponse(status: status, body: Data("private-server-secret".utf8)),
      ])
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("An HTTP failure became sharing metadata.")
      } catch {
        XCTAssertEqual(error as? CloudError, .http(status))
        XCTAssertFalse(String(describing: error).contains("private-server-secret"))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 4)
    }
    let transport = ItemSharingTransport([
      fixture.capability(), fixture.discovery(),
      fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
      fixture.ocs([], status: 403, message: "private-server-secret"),
    ])
    do {
      _ = try await ItemSharingClient(account: fixture.account, transport: transport)
        .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
      XCTFail("A failed OCS status became an empty successful list.")
    } catch {
      XCTAssertEqual(error as? ItemSharingError, .ocs(403))
      XCTAssertFalse(error.localizedDescription.contains("private-server-secret"))
    }
  }

  func testMockTransportCannotBypassCapabilityOrShareBodyBounds() async throws {
    for phase in [0, 3] {
      var replies = [
        fixture.capability(), fixture.discovery(),
        fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
        fixture.ocs([]),
      ]
      let bound =
        phase == 0 ? ItemSharingClient.maximumCapabilityBytes : ItemSharingClient.maximumShareBytes
      replies[phase] = HTTPResponse(status: 200, body: Data(repeating: 32, count: bound + 1))
      let transport = ItemSharingTransport(replies)
      do {
        _ = try await ItemSharingClient(account: fixture.account, transport: transport)
          .inspect(fixture.item(), in: fixture.space, credential: fixture.credential)
        XCTFail("An oversized response bypassed the declared adapter limit.")
      } catch {
        XCTAssertEqual(error as? CloudError, .responseTooLarge)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, phase + 1)
    }
  }

  func testCancellationBeforeAndAfterEveryPhaseCannotReturnAnInspection() async throws {
    for cancelAt in 0...4 {
      let transport = ItemSharingTransport(
        [
          fixture.capability(), fixture.discovery(),
          fixture.listing([fixture.rootRow(), fixture.row(fixture.item().url, id: "target")]),
          fixture.ocs([]),
        ], cancelAt: cancelAt)
      let client = ItemSharingClient(account: fixture.account, transport: transport)
      let item = fixture.item()
      let space = fixture.space
      let credential = fixture.credential
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await client.inspect(item, in: space, credential: credential)
      }
      do {
        _ = try await task.value
        XCTFail("A cancelled request published sharing metadata.")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }
}

enum ItemSharingFixtures {
  static let server = URL(string: "https://cloud.example.test")!
  static var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Synthetic")
  }
  static var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/storage"),
      rootItemID: "root")
  }
  static var credential: AccessCredential { .bearer("synthetic-token") }

  static func item(
    url: URL? = nil, id: String = "target", folder: Bool = false, encrypted: Bool = false
  ) -> CloudItem {
    CloudItem(
      id: id, name: folder ? "Folder" : "Old name.txt",
      url: url
        ?? space.davRoot.appendingPathComponent(folder ? "Folder" : "Plan.txt", isDirectory: folder),
      isFolder: folder, size: 12, modifiedAt: nil, etag: "\"old\"", isEncryptedBoundary: encrypted)
  }

  static func capability(_ sharing: [String: Any] = ["api_enabled": true]) -> HTTPResponse {
    ocs(["capabilities": ["files_sharing": sharing]])
  }

  static func ocs(
    _ data: Any, status: Any = 100, message: String = "OK", extraMeta: [String: Any] = [:]
  ) -> HTTPResponse {
    var meta = extraMeta
    meta["statuscode"] = status
    meta["message"] = message
    return HTTPResponse(
      status: 200,
      body: try! JSONSerialization.data(withJSONObject: ["ocs": ["meta": meta, "data": data]]))
  }

  static func share(
    id: String = "42", source: String? = "target", type: Int = 0, permissions: Int = 1
  ) -> [String: Any] {
    var result: [String: Any] = [
      "id": id, "share_type": type, "permissions": permissions,
      "share_with": "recipient", "share_with_displayname": "Synthetic Person", "item_type": "file",
      "path": "/Plan.txt", "name": "A label", "expiration": "2027-02-01",
      "url": "https://cloud.example.test/s/private-public-token", "token": "private-public-token",
      "password": "private-password",
    ]
    if let source { result["item_source"] = source }
    return result
  }

  static func discovery() -> HTTPResponse {
    HTTPResponse(
      status: 200,
      body: try! JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": space.id, "name": space.name,
            "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
          ]
        ]
      ]))
  }

  static func rootRow() -> String { row(space.davRoot, id: space.rootItemID, folder: true) }

  static func listing(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(
      status: 207,
      body: Data(
        "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows.joined())</d:multistatus>"
          .utf8))
  }

  static func row(
    _ url: URL, id: String, name: String? = nil, folder: Bool = false, encrypted: Bool = false
  ) -> String {
    """
    <d:response><d:href>\(escape(url.absoluteString))</d:href><d:propstat><d:prop>
    <oc:fileid>\(escape(id))</oc:fileid><oc:name>\(escape(name ?? url.lastPathComponent))</oc:name>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;current&quot;</d:getetag>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id>\(encrypted ? "encrypted" : "")</v:integrity-id>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  private static func escape(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }
}
