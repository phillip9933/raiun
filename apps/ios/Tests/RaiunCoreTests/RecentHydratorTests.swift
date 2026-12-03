import Foundation
import XCTest

@testable import RaiunCore

private actor RecentHydrationTransport: HTTPTransport {
  private var replies: [HTTPResponse]
  private var requests: [URLRequest] = []
  private let cancelAt: Int?

  init(_ replies: [HTTPResponse], cancelAt: Int? = nil) {
    self.replies = replies
    self.cancelAt = cancelAt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    if requests.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
    guard !replies.isEmpty else { throw CloudError.network }
    return replies.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
}

final class RecentHydratorTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Synthetic")
  }
  private var space: CloudSpace {
    CloudSpace(
      id: "drive", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/storage"),
      rootItemID: "root")
  }
  private var credential: AccessCredential { .bearer("synthetic-token") }

  func testNestedRecentUsesOneFreshDiscoveryAndAuthoritativeParentMetadata() async throws {
    let folder = space.davRoot.appendingPathComponent("A + B", isDirectory: true)
    let target = locator(
      url: folder.appendingPathComponent("Plan.txt"), id: "storage$id!/file name")
    let fresh = CloudSpace(
      id: space.id, name: "Fresh Space name", davRoot: space.davRoot, rootItemID: "fresh-root")
    let transport = RecentHydrationTransport([
      discovery([fresh]),
      listing([
        row(space.davRoot, id: "fresh-root", folder: true), row(folder, id: "folder", folder: true),
      ]),
      listing([
        row(folder, id: "folder", folder: true),
        row(target.url, id: target.resourceID, name: "Fresh name.txt"),
      ]),
    ])
    let result = try await SearchHydrator(account: account, transport: transport).resolve(
      target, credential: credential)
    XCTAssertEqual(result.accountID, account.id)
    XCTAssertEqual(result.space, fresh)
    XCTAssertEqual(result.parentFolder, folder)
    XCTAssertEqual(result.item.id, target.resourceID)
    XCTAssertEqual(result.item.name, "Fresh name.txt")
    XCTAssertEqual(result.item.etag, "\"v1\"")
    XCTAssertFalse(result.item.isFolder)
    XCTAssertEqual(result.parentItems.map(\.id), [target.resourceID])
    XCTAssertEqual(result.breadcrumbs.map(\.url), [space.davRoot, folder])
    XCTAssertEqual(result.breadcrumbs.map(\.name), ["Fresh Space name", "A + B"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.dropFirst().map(\.url), [space.davRoot, folder])
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token"
      })
    XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Destination") == nil })
  }

  func testMovedMissingAndSameNameReplacementNeverResolveToAnotherFile() async throws {
    let target = locator(id: "caf\u{E9}")
    let rows = [
      [],
      [row(space.davRoot.appendingPathComponent("Moved.txt"), id: target.resourceID)],
      [row(target.url, id: "replacement")],
      [row(target.url, id: "cafe\u{301}")],
    ]
    for contents in rows {
      let transport = RecentHydrationTransport([discovery(), listing([rootRow()] + contents)])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("A missing or replaced last-known location cannot become another recent file.")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .staleResource)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    }
  }

  func testFolderAtRecordedFilePathIsRejectedEvenWhenItsIDMatches() async throws {
    let target = locator()
    let transport = RecentHydrationTransport([
      discovery(), listing([rootRow(), row(target.url, id: target.resourceID, folder: true)]),
    ])
    do {
      _ = try await SearchHydrator(account: account, transport: transport).resolve(
        target, credential: credential)
      XCTFail("Recents contains presented files, not folders.")
    } catch {
      XCTAssertEqual(error as? SearchHydrationError, .staleResource)
    }
  }

  func testExactAccountServerAndForeignURLAreRefusedBeforeDiscovery() async throws {
    let foreign = URL(string: "https://other.example.test/dav/spaces/storage/Plan.txt")!
    let cases = [
      locator(accountID: "other-account"),
      locator(server: URL(string: "https://other.example.test")!),
      locator(server: server.appendingPathComponent("other-base")),
      locator(url: foreign),
      locator(spaceID: " "),
      locator(id: " "),
      locator(url: space.davRoot.appendingPathComponent("Secret.vault/Plan.txt")),
    ]
    for target in cases {
      let transport = RecentHydrationTransport([])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("An unbound or foreign locator cannot start discovery.")
      } catch {
        XCTAssertTrue(error is SearchHydrationError || error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
    let unicodeAccount = CloudAccount(id: "caf\u{E9}", server: server, displayName: "Synthetic")
    let transport = RecentHydrationTransport([])
    do {
      _ = try await SearchHydrator(account: unicodeAccount, transport: transport).resolve(
        locator(accountID: "cafe\u{301}"), credential: credential)
      XCTFail("Canonical Unicode equality cannot cross an account binding.")
    } catch {
      XCTAssertEqual(error as? SearchHydrationError, .invalidLocator)
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)

    let boundServer = server.appendingPathComponent("caf\u{E9}")
    let bound = CloudAccount(id: account.id, server: boundServer, displayName: "Synthetic")
    let alternateServer = server.appendingPathComponent("cafe\u{301}")
    let serverTransport = RecentHydrationTransport([])
    do {
      _ = try await SearchHydrator(account: bound, transport: serverTransport).resolve(
        locator(
          url: boundServer.appendingPathComponent("dav/spaces/storage/Plan.txt"),
          server: alternateServer),
        credential: credential)
      XCTFail("Canonical Unicode equality cannot cross the saved server binding.")
    } catch {
      XCTAssertEqual(error as? SearchHydrationError, .invalidLocator)
    }
    let serverRequests = await serverTransport.recorded()
    XCTAssertTrue(serverRequests.isEmpty)
  }

  func testExactSpaceIDAndUniqueRootOwnershipAreRequiredFromFreshDiscovery() async throws {
    let target = locator(spaceID: "caf\u{E9}")
    let differentID = CloudSpace(
      id: "cafe\u{301}", name: "Other", davRoot: space.davRoot, rootItemID: space.rootItemID)
    let duplicateOwner = CloudSpace(
      id: "other", name: "Other", davRoot: space.davRoot, rootItemID: space.rootItemID)
    for spaces in [[], [differentID], [space, duplicateOwner]] {
      let recent = spaces.count == 2 ? locator() : target
      let transport = RecentHydrationTransport([discovery(spaces)])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          recent, credential: credential)
        XCTFail("A missing, byte-different or ambiguously owned Space cannot hydrate Recents.")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .invalidLocator)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testFreshRootRejectsForeignGeometrySiblingPrefixAndSpaceRoot() async throws {
    let alternate = CloudSpace(
      id: space.id, name: space.name,
      davRoot: server.appendingPathComponent("dav/spaces/another"), rootItemID: "another-root")
    let unicodeRoot = CloudSpace(
      id: space.id, name: space.name,
      davRoot: server.appendingPathComponent("dav/spaces/Caf\u{E9}"), rootItemID: "unicode-root")
    let cases = [
      (locator(), alternate),
      (locator(url: server.appendingPathComponent("dav/spaces/storage-other/Plan.txt")), space),
      (locator(url: space.davRoot), space),
      (locator(url: server.appendingPathComponent("dav/spaces/Cafe\u{301}/Plan.txt")), unicodeRoot),
    ]
    for (target, discoveredSpace) in cases {
      let transport = RecentHydrationTransport([discovery([discoveredSpace])])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("A last-known path must belong below the freshly discovered Space root.")
      } catch {
        XCTAssertEqual(error as? CloudError, .invalidEndpoint)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testEncryptedTargetAndAncestorNeverBecomeAnActionableLocation() async throws {
    let folder = space.davRoot.appendingPathComponent("Private", isDirectory: true)
    let cases = [
      (locator(), [rootRow(), row(locator().url, id: "target", encrypted: true)]),
      (
        locator(url: folder.appendingPathComponent("Plan.txt")),
        [rootRow(), row(folder, id: "folder", folder: true, encrypted: true)]
      ),
    ]
    for (target, contents) in cases {
      let transport = RecentHydrationTransport([discovery(), listing(contents)])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("Ordinary location checking must not cross filtered encrypted metadata.")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .staleResource)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    }
    let vault = HTTPResponse(
      status: 200,
      body: Data(
        #"{"value":[{"id":"drive","name":"Encrypted","@libre.graph.contentType":"application/vnd.opencloud.vault"}]}"#
          .utf8))
    let transport = RecentHydrationTransport([vault])
    do {
      _ = try await SearchHydrator(account: account, transport: transport).resolve(
        locator(), credential: credential)
      XCTFail("An encrypted Space cannot hydrate an ordinary recent file.")
    } catch {
      XCTAssertEqual(error as? SearchHydrationError, .invalidLocator)
    }
  }

  func testDepthLimitStopsBeforeAnyFolderListing() async throws {
    let parts = Array(repeating: "Nested", count: 32) + ["Plan.txt"]
    let target = locator(url: parts.reduce(space.davRoot) { $0.appendingPathComponent($1) })
    let transport = RecentHydrationTransport([discovery()])
    do {
      _ = try await SearchHydrator(account: account, transport: transport).resolve(
        target, credential: credential)
      XCTFail("More than 32 ordinary folder listings must not start.")
    } catch {
      XCTAssertEqual(error as? SearchHydrationError, .requestLimit)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testCancellationBeforeAndAfterEachRequestCannotPublishALocation() async throws {
    let folder = space.davRoot.appendingPathComponent("Folder", isDirectory: true)
    let target = locator(url: folder.appendingPathComponent("Plan.txt"))
    for cancelAt in 0...3 {
      let transport = RecentHydrationTransport(
        [
          discovery(), listing([rootRow(), row(folder, id: "folder", folder: true)]),
          listing([row(folder, id: "folder", folder: true), row(target.url, id: target.resourceID)]
          ),
        ], cancelAt: cancelAt)
      let hydrator = SearchHydrator(account: account, transport: transport)
      let authorization = credential
      let task = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await hydrator.resolve(target, credential: authorization)
      }
      do {
        _ = try await task.value
        XCTFail("A cancelled recent location check returned a browser context.")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  private func locator(
    url: URL? = nil, id: String = "target", accountID: String? = nil,
    server: URL? = nil, spaceID: String = "drive"
  ) -> RecentFileLocator {
    RecentFileLocator(
      accountID: accountID ?? account.id, server: server ?? self.server, spaceID: spaceID,
      resourceID: id, url: url ?? space.davRoot.appendingPathComponent("Plan.txt"),
      name: "Old cached name.txt", openedAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  private func discovery(_ spaces: [CloudSpace]? = nil) -> HTTPResponse {
    let rows: [[String: Any]] = (spaces ?? [space]).map {
      [
        "id": $0.id, "name": $0.name,
        "root": ["id": $0.rootItemID, "webDavUrl": $0.davRoot.absoluteString],
      ]
    }
    return HTTPResponse(
      status: 200, body: try! JSONSerialization.data(withJSONObject: ["value": rows]))
  }

  private func rootRow() -> String { row(space.davRoot, id: space.rootItemID, folder: true) }

  private func listing(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(
      status: 207,
      body: Data(
        "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows.joined())</d:multistatus>"
          .utf8))
  }

  private func row(
    _ url: URL, id: String, folder: Bool = false, name: String? = nil, encrypted: Bool = false
  ) -> String {
    """
    <d:response><d:href>\(escaped(url.absoluteString))</d:href><d:propstat><d:prop>
    <oc:fileid>\(escaped(id))</oc:fileid><oc:name>\(escaped(name ?? url.lastPathComponent))</oc:name>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id>\(encrypted ? "encrypted" : "")</v:integrity-id>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  private func escaped(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }
}
