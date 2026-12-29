import Foundation
import XCTest

@testable import RaiunCore

private actor HydrationTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var requests: [URLRequest] = []
  private let cancelAtRequest: Int?

  init(_ responses: [HTTPResponse], cancelAtRequest: Int? = nil) {
    self.responses = responses
    self.cancelAtRequest = cancelAtRequest
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    if requests.count == cancelAtRequest { withUnsafeCurrentTask { $0?.cancel() } }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
}

final class SearchHydratorTests: XCTestCase {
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

  func testRootFileUsesFreshSpaceAndAuthoritativeParentItemsWithoutOpeningOrMutating() async throws
  {
    let renamed = CloudSpace(
      id: space.id, name: "New Space name", davRoot: space.davRoot, rootItemID: space.rootItemID)
    let target = locator(id: "storage$id!/folder name")
    let sibling = space.davRoot.appendingPathComponent("Sibling.txt")
    let transport = HydrationTransport([
      discovery([renamed]),
      listing([
        rootRow(), row(target.url, id: target.resourceID, name: "Authoritative name.txt"),
        row(sibling, id: "sibling"),
      ]),
    ])

    let result = try await SearchHydrator(account: account, transport: transport).resolve(
      target, credential: credential)

    XCTAssertEqual(result.accountID, account.id)
    XCTAssertEqual(result.space, renamed)
    XCTAssertEqual(result.parentFolder, space.davRoot)
    XCTAssertEqual(result.parentItems.map(\.id), [target.resourceID, "sibling"])
    XCTAssertEqual(result.item.name, "Authoritative name.txt")
    XCTAssertEqual(result.item.etag, "\"v1\"")
    XCTAssertEqual(result.item.size, 12)
    XCTAssertEqual(result.breadcrumbs.map(\.name), ["New Space name"])
    XCTAssertEqual(result.breadcrumbs.map(\.url), [space.davRoot])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "1")
    XCTAssertTrue(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token"
      })
    XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Destination") == nil })
  }

  func testNestedTraversalPreservesLiteralPlusAndProducesRootThroughParentBreadcrumbsOnly()
    async throws
  {
    let first = space.davRoot.appendingPathComponent("Projects", isDirectory: true)
    let second = first.appendingPathComponent("A + B & notes", isDirectory: true)
    let target = locator(url: second.appendingPathComponent("Plan + draft.txt"))
    let transport = HydrationTransport([
      discovery(), listing([rootRow(), row(first, id: "first", folder: true)]),
      listing([row(first, id: "first", folder: true), row(second, id: "second", folder: true)]),
      listing([row(second, id: "second", folder: true), row(target.url, id: target.resourceID)]),
    ])

    let result = try await SearchHydrator(account: account, transport: transport).resolve(
      target, credential: credential)

    XCTAssertEqual(result.parentFolder, second)
    XCTAssertEqual(result.breadcrumbs.map(\.name), ["Personal", "Projects", "A + B & notes"])
    XCTAssertEqual(result.breadcrumbs.map(\.url), [space.davRoot, first, second])
    XCTAssertEqual(result.item.url, target.url)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.dropFirst().map(\.url), [space.davRoot, first, second])
    XCTAssertTrue(requests.allSatisfy { $0.url?.host == server.host })
  }

  func testFolderResultReturnsItsParentWithoutListingTheTargetFolder() async throws {
    let target = locator(url: space.davRoot.appendingPathComponent("Folder/"), folder: true)
    let transport = HydrationTransport([
      discovery(), listing([rootRow(), row(target.url, id: "target", folder: true)]),
    ])
    let result = try await SearchHydrator(account: account, transport: transport).resolve(
      target, credential: credential)
    XCTAssertTrue(result.item.isFolder)
    XCTAssertEqual(result.parentFolder, space.davRoot)
    XCTAssertEqual(result.breadcrumbs.count, 1)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
    XCTAssertFalse(requests.contains { $0.url == target.url })
  }

  func testUnsafeAccountPathsVaultsAndSpaceRootAreRejectedBeforeAnyRequest() async throws {
    let invalid = [
      locator(accountID: "other-account"),
      locator(url: URL(string: "https://foreign.example.test/dav/spaces/storage/Plan.txt")!),
      locator(url: server.appendingPathComponent("dav/spaces/storage-other/Plan.txt")),
      locator(url: space.davRoot, folder: true),
      locator(url: space.davRoot.appendingPathComponent("Secret.vault/Plan.txt")),
      locator(
        url: URL(string: "https://cloud.example.test/dav/spaces/storage/%252e%252e/Plan.txt")!),
    ]
    for target in invalid {
      let transport = HydrationTransport([])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("An unadmitted search locator reached discovery.")
      } catch { XCTAssertTrue(error is SearchHydrationError || error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testFreshDiscoveryRejectsMissingSpaceChangedRootAndChangedRootIdentity() async throws {
    let invalid: [[CloudSpace]] = [
      [],
      [CloudSpace(id: "other", name: "Other", davRoot: space.davRoot, rootItemID: "root")],
      [
        CloudSpace(
          id: space.id, name: space.name, davRoot: space.davRoot, rootItemID: "replacement")
      ],
      [
        CloudSpace(
          id: space.id, name: space.name,
          davRoot: server.appendingPathComponent("dav/spaces/replacement"), rootItemID: "root")
      ],
      [
        space,
        CloudSpace(
          id: "ambiguous", name: "Other owner", davRoot: space.davRoot, rootItemID: "root"),
      ],
    ]
    for spaces in invalid {
      let transport = HydrationTransport([discovery(spaces)])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          locator(), credential: credential)
        XCTFail("A stale Space was admitted.")
      } catch { XCTAssertEqual(error as? SearchHydrationError, .invalidLocator) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testMissingMovedReplacedAndChangedTypeResultsCannotBecomeBrowserItems() async throws {
    let target = locator()
    let invalid = [
      [], [row(target.url, id: "replacement")],
      [row(target.url, id: target.resourceID, folder: true)],
      [row(space.davRoot.appendingPathComponent("Moved.txt"), id: target.resourceID)],
    ]
    for rows in invalid {
      let transport = HydrationTransport([discovery(), listing([rootRow()] + rows)])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("A stale result became an authoritative browser item.")
      } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
    }
  }

  func testOpaqueResourceIdentityIsComparedExactlyRatherThanByUnicodeEquivalence() async throws {
    let target = locator(id: "caf\u{00e9}")
    let transport = HydrationTransport([
      discovery(), listing([rootRow(), row(target.url, id: "cafe\u{0301}")]),
    ])
    do {
      _ = try await SearchHydrator(account: account, transport: transport).resolve(
        target, credential: credential)
      XCTFail("A different opaque resource ID was accepted.")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
  }

  func testNonFolderAndEncryptedAncestorsAreNeverTraversed() async throws {
    let ancestor = space.davRoot.appendingPathComponent("Ancestor", isDirectory: true)
    XCTAssertEqual(
      ancestor.absoluteString, "https://cloud.example.test/dav/spaces/storage/Ancestor/")
    let target = locator(url: ancestor.appendingPathComponent("Plan.txt"))
    for ancestorRow in [
      row(ancestor, id: "ancestor"), row(ancestor, id: "ancestor", folder: true, encrypted: true),
    ] {
      let transport = HydrationTransport([discovery(), listing([rootRow(), ancestorRow])])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("A nonordinary ancestor was traversed.")
      } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
    let transport = HydrationTransport([
      discovery(), listing([rootRow(), row(ancestor, id: "ancestor", folder: true)]),
      listing([
        row(ancestor, id: "ancestor", folder: true, encrypted: true), row(target.url, id: "target"),
      ]),
    ])
    do {
      _ = try await SearchHydrator(account: account, transport: transport).resolve(
        target, credential: credential)
      XCTFail("An ancestor encrypted since its parent listing was admitted.")
    } catch { XCTAssertEqual(error as? CloudError, .vaultUnsupported) }
  }

  func testMissingSelfDuplicateHrefAndForeignOrPartialListingsFailTheWholeResolution() async throws
  {
    let target = locator()
    let child = row(target.url, id: "target")
    let invalid = [
      [child], [rootRow(), child, child],
      [
        rootRow(),
        row(URL(string: "https://foreign.example.test/dav/spaces/storage/Plan.txt")!, id: "target"),
      ],
      [
        rootRow(),
        child.replacingOccurrences(of: "HTTP/1.1 200 OK", with: "HTTP/1.1 403 Forbidden"),
      ],
      [row(space.davRoot, id: "wrong-root", folder: true), child],
    ]
    for rows in invalid {
      let transport = HydrationTransport([discovery(), listing(rows)])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          target, credential: credential)
        XCTFail("An incomplete or ambiguous parent listing was returned.")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 2)
    }
  }

  func testThirtyTwoListingBoundarySucceedsButDeeperLocatorMakesNoRequests() async throws {
    var parents = [space.davRoot]
    for depth in 1...31 {
      parents.append(parents.last!.appendingPathComponent("Folder\(depth)", isDirectory: true))
    }
    let target = locator(url: parents.last!.appendingPathComponent("Plan.txt"))
    var responses = [discovery()]
    for (index, parent) in parents.enumerated() {
      let current = row(parent, id: index == 0 ? "root" : "folder\(index)", folder: true)
      let child =
        index + 1 < parents.count
        ? row(parents[index + 1], id: "folder\(index + 1)", folder: true)
        : row(target.url, id: "target")
      responses.append(listing([current, child]))
    }
    let transport = HydrationTransport(responses)
    let result = try await SearchHydrator(account: account, transport: transport).resolve(
      target, credential: credential)
    XCTAssertEqual(result.breadcrumbs.count, 32)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.filter { $0.httpMethod == "PROPFIND" }.count, 32)

    let tooDeep = locator(url: parents.last!.appendingPathComponent("OneMore/Plan.txt"))
    let refused = HydrationTransport([])
    do {
      _ = try await SearchHydrator(account: account, transport: refused).resolve(
        tooDeep, credential: credential)
      XCTFail("A locator beyond the listing budget was admitted.")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .requestLimit) }
    let rejectedRequests = await refused.recorded()
    XCTAssertTrue(rejectedRequests.isEmpty)
  }

  func testCancellationAtEachNetworkBoundaryCannotReturnAPartialLocation() async throws {
    let parent = space.davRoot.appendingPathComponent("Folder", isDirectory: true)
    XCTAssertEqual(parent.absoluteString, "https://cloud.example.test/dav/spaces/storage/Folder/")
    let target = locator(url: parent.appendingPathComponent("Plan.txt"))
    let responses = [
      discovery(), listing([rootRow(), row(parent, id: "parent", folder: true)]),
      listing([row(parent, id: "parent", folder: true), row(target.url, id: "target")]),
    ]
    for cancelAt in 0...3 {
      let transport = HydrationTransport(responses, cancelAtRequest: cancelAt)
      let hydrator = SearchHydrator(account: account, transport: transport)
      let authorization = credential
      let operation = Task {
        if cancelAt == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        return try await hydrator.resolve(target, credential: authorization)
      }
      do {
        _ = try await operation.value
        XCTFail("A cancelled hydration returned a location.")
      } catch { XCTAssertTrue(error is CancellationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, cancelAt)
    }
  }

  func testHttpFailureNeverRetriesOrSearchesAnotherLocation() async throws {
    for status in [302, 401, 403, 404, 500] {
      let transport = HydrationTransport([discovery(), HTTPResponse(status: status, body: Data())])
      do {
        _ = try await SearchHydrator(account: account, transport: transport).resolve(
          locator(), credential: credential)
        XCTFail("A failed parent lookup returned a location.")
      } catch { XCTAssertEqual(error as? CloudError, .http(status)) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    }
  }

  func testFavoriteLocatorDerivesFileOrFolderKindFromFreshParentMetadata() async throws {
    for folder in [false, true] {
      let url = space.davRoot.appendingPathComponent("Favorite", isDirectory: folder)
      let target = FavoriteLocator(
        accountID: account.id, space: space, resourceID: "favorite", url: url)
      let transport = HydrationTransport([
        discovery(), listing([rootRow(), row(url, id: "favorite", folder: folder)]),
      ])
      let result = try await SearchHydrator(account: account, transport: transport).resolve(
        target, credential: credential)
      XCTAssertEqual(result.item.isFolder, folder)
      XCTAssertEqual(result.item.id, "favorite")
      XCTAssertEqual(result.parentFolder, space.davRoot)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    }
  }

  func testFavoriteLocatorRetainsAccountAndResourceIdentityChecksWithoutAnExpectedKind()
    async throws
  {
    let url = space.davRoot.appendingPathComponent("Favorite")
    let wrongAccount = FavoriteLocator(
      accountID: "other", space: space, resourceID: "favorite", url: url)
    let refused = HydrationTransport([])
    do {
      _ = try await SearchHydrator(account: account, transport: refused).resolve(
        wrongAccount, credential: credential)
      XCTFail("A Favorite locator cannot cross account admission.")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .invalidLocator) }
    let noRequests = await refused.recorded()
    XCTAssertTrue(noRequests.isEmpty)
    let target = FavoriteLocator(
      accountID: account.id, space: space, resourceID: "favorite", url: url)
    let replaced = HydrationTransport([
      discovery(), listing([rootRow(), row(url, id: "replacement")]),
    ])
    do {
      _ = try await SearchHydrator(account: account, transport: replaced).resolve(
        target, credential: credential)
      XCTFail("An unknown kind must not allow a replacement identity.")
    } catch { XCTAssertEqual(error as? SearchHydrationError, .staleResource) }
  }

  func testSavedFolderShortcutRoundTripsAndRequiresFreshOrdinaryFolder() async throws {
    let owner = CloudAccount(id: UUID().uuidString, server: server, displayName: "Private account")
    let parent = space.davRoot.appendingPathComponent("Parent", isDirectory: true)
    let url = parent.appendingPathComponent("Folder", isDirectory: true)
    let folder = CloudItem(
      id: "folder-id", name: "Private folder label", url: url, isFolder: true,
      size: nil, modifiedAt: nil, etag: nil)
    let saved = try SavedShortcut(account: owner, space: space, item: folder)
    let encoded = try JSONEncoder().encode(saved)
    let text = String(decoding: encoded, as: UTF8.self)
    XCTAssertFalse(text.contains(owner.displayName))
    let restored = try JSONDecoder().decode(SavedShortcut.self, from: encoded)
    XCTAssertEqual(restored.id, saved.id)
    XCTAssertTrue(restored.isFolder)
    XCTAssertEqual(restored.displayName, folder.name)
    XCTAssertEqual(restored.spaceLabel, space.name)
    XCTAssertEqual(restored.parentPath, "Parent")
    XCTAssertNotEqual(
      try SavedShortcut(account: owner, space: space, item: folder).id, saved.id)

    let parents = [rootRow(), row(parent, id: "parent", folder: true)]
    let parentRow = row(parent, id: "parent", folder: true)
    let valid = row(url, id: folder.id, folder: true)
    let accepted = HydrationTransport([discovery(), listing(parents), listing([parentRow, valid])])
    let location = try await restored.resolve(
      account: owner, credential: credential, transport: accepted)
    XCTAssertEqual(location.item.id, folder.id)
    XCTAssertEqual(location.parentFolder, parent)

    let rejected = [
      [discovery(), listing(parents), listing([parentRow])],
      [discovery(), listing(parents), listing([parentRow, row(url, id: "other", folder: true)])],
      [discovery(), listing(parents), listing([parentRow, row(url, id: folder.id)])],
      [
        discovery(),
        listing([rootRow(), row(parent, id: "parent", folder: true, encrypted: true)]),
      ],
      [
        discovery([
          CloudSpace(
            id: space.id, name: space.name, davRoot: space.davRoot, rootItemID: "new-root")
        ])
      ],
    ]
    for responses in rejected {
      let transport = HydrationTransport(responses)
      do {
        _ = try await restored.resolve(account: owner, credential: credential, transport: transport)
        XCTFail("A missing, replaced or encrypted folder must require a new save.")
      } catch { XCTAssertTrue(error is SearchHydrationError || error is CloudError) }
    }
  }

  func testSavedFileShortcutRefusesAReplacementFolderOrVault() async throws {
    let owner = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let url = space.davRoot.appendingPathComponent("Plan.txt")
    let item = CloudItem(
      id: "plan", name: "Plan.txt", url: url, isFolder: false, size: 4, modifiedAt: nil,
      etag: "\"v1\"")
    let saved = try SavedShortcut(account: owner, space: space, item: item)
    let encoded = try JSONEncoder().encode(saved)
    let restored = try JSONDecoder().decode(SavedShortcut.self, from: encoded)
    XCTAssertFalse(restored.isFolder)
    let correct = HydrationTransport([discovery(), listing([rootRow(), row(url, id: item.id)])])
    let location = try await restored.resolve(
      account: owner, credential: credential, transport: correct)
    XCTAssertEqual(location.item.id, item.id)
    XCTAssertEqual(location.parentFolder, space.davRoot)

    for changed in [
      row(url, id: "other"),
      row(url, id: item.id, folder: true),
      row(url, id: item.id, encrypted: true),
    ] {
      let transport = HydrationTransport([discovery(), listing([rootRow(), changed])])
      do {
        _ = try await restored.resolve(account: owner, credential: credential, transport: transport)
        XCTFail("The previous file must not open a replacement or vault.")
      } catch { XCTAssertTrue(error is SearchHydrationError || error is CloudError) }
    }
  }

  func testSavedItemCodeCanOnlyBeRetainedForTheSameOrdinaryLocation() throws {
    let owner = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let url = space.davRoot.appendingPathComponent("Plan.txt")
    func stored(_ id: String, _ name: String) throws -> SavedShortcut {
      try SavedShortcut(
        account: owner, space: space,
        item: CloudItem(
          id: id, name: name, url: url, isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\""))
    }
    let original = try stored("plan", "Previous label")
    let update = try stored("plan", "Current label")
    let refreshed = try update.retainingCode(from: original)
    XCTAssertEqual(refreshed.id, original.id)
    XCTAssertEqual(refreshed.displayName, "Current label")
    XCTAssertThrowsError(try stored("replacement", "Plan.txt").retainingCode(from: original))
  }

  func testSavedFolderShortcutRefusesAccountOrServerChangeBeforeDiscovery() async throws {
    let owner = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let folder = CloudItem(
      id: "folder", name: "Folder", url: space.davRoot.appendingPathComponent("Folder"),
      isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    let saved = try SavedShortcut(account: owner, space: space, item: folder)
    let mismatches = [
      CloudAccount(id: UUID().uuidString, server: server, displayName: owner.displayName),
      CloudAccount(
        id: owner.id, server: server.appendingPathComponent("subpath"),
        displayName: owner.displayName),
    ]
    for other in mismatches {
      let transport = HydrationTransport([])
      do {
        _ = try await saved.resolve(account: other, credential: credential, transport: transport)
        XCTFail("A saved shortcut must never fall through to another account or server.")
      } catch { XCTAssertEqual(error as? FolderShortcutError, .unavailable) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  private func locator(
    url: URL? = nil, id: String = "target", folder: Bool = false, accountID: String? = nil
  ) -> SearchLocator {
    SearchLocator(
      accountID: accountID ?? account.id, space: space, resourceID: id,
      url: url ?? space.davRoot.appendingPathComponent("Plan.txt"), name: "Old search title",
      isFolder: folder)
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

  private func rootRow() -> String { row(space.davRoot, id: "root", folder: true) }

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

  private func escaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }
}
