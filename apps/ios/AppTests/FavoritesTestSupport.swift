#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  private enum FavoritesGateFailure: Error { case timeout }

  actor FavoritesGate<Value: Sendable> {
    private let started = XCTestExpectation(description: "Synthetic Favorites operation entered")
    private var released: Value?
    private var result: CheckedContinuation<Value, Never>?

    func value() async -> Value {
      started.fulfill()
      if let released { return released }
      // Deliberately ignore cancellation to exercise late-publication protection.
      return await withCheckedContinuation { result = $0 }
    }
    func entered() async throws {
      let state = await XCTWaiter().fulfillment(of: [started], timeout: 5)
      guard state == .completed else { throw FavoritesGateFailure.timeout }
    }
    func release(_ value: Value) {
      released = value
      result?.resume(returning: value)
      result = nil
    }
  }

  actor FavoritesEffects {
    private(set) var authorizations = 0
    private(set) var snapshots = 0
    private(set) var actions: [Bool] = []
    func authorize() -> AccessCredential {
      authorizations += 1
      return .bearer("fixture-only")
    }
    func fetched() -> Int {
      snapshots += 1
      return snapshots
    }
    func changed(_ desired: Bool) { actions.append(desired) }
  }

  private actor FavoritesHostTransport: HTTPTransport {
    private var responses: [HTTPResponse]
    init(_ responses: [HTTPResponse]) { self.responses = responses }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      try Task.checkCancellation()
      guard !responses.isEmpty else { throw CloudError.network }
      return responses.removeFirst()
    }
  }

  struct FavoritesHostData: Sendable {
    let accountID = UUID().uuidString
    let server = URL(string: "https://favorites.example.invalid")!
    let folder: Bool
    init(folder: Bool = false) { self.folder = folder }
    var account: SavedAccount {
      SavedAccount(id: accountID, server: server, username: "fixture", displayName: "Sample")
    }
    var cloud: CloudAccount { CloudAccount(id: accountID, server: server, displayName: "Sample") }
    var space: CloudSpace {
      CloudSpace(
        id: "personal", name: "Personal",
        davRoot: server.appendingPathComponent("dav/spaces/personal", isDirectory: true),
        rootItemID: "root")
    }
    var item: CloudItem {
      CloudItem(
        id: "storage$id!/name", name: "Plan.txt",
        url: space.davRoot.appendingPathComponent("Plan.txt"), isFolder: folder, size: 12,
        modifiedAt: nil, etag: "\"v1\"")
    }

    func snapshot(empty: Bool = false) async throws -> FavoriteSnapshot {
      let capability = HTTPResponse(
        status: 200,
        body: Data(
          "{\"ocs\":{\"data\":{\"capabilities\":{\"dav\":{\"reports\":[\"search-files\"]}}}}}".utf8)
      )
      let rows =
        empty
        ? ""
        : "<d:response><d:href>\(item.url.absoluteString)</d:href><d:propstat><d:prop><oc:fileid>\(item.id)</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
      let report = HTTPResponse(
        status: 207, body: envelope(rows), contentRange: empty ? "*/0" : "items 0-0/1")
      return try await FavoriteInventoryClient(
        account: cloud, transport: FavoritesHostTransport([capability, discovery(), report])
      ).snapshot(credential: .bearer("fixture-only"))
    }

    func location(_ locator: FavoriteLocator) async throws -> SearchLocation {
      let rows =
        row(space.davRoot, id: "root", folder: true) + row(item.url, id: item.id, folder: folder)
      return try await SearchHydrator(
        account: cloud,
        transport: FavoritesHostTransport([
          discovery(), HTTPResponse(status: 207, body: envelope(rows)),
        ])
      ).resolve(locator, credential: .bearer("fixture-only"))
    }

    private func discovery() -> HTTPResponse {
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
    private func envelope(_ rows: String) -> Data {
      Data(
        "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(rows)</d:multistatus>"
          .utf8)
    }
    private func row(_ url: URL, id: String, folder: Bool) -> String {
      "<d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype><d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag><d:getcontenttype>text/plain</d:getcontenttype><v:integrity-id/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
    }
  }

  @MainActor
  struct FavoritesHarness {
    let data: FavoritesHostData
    let root: URL
    let disk: FavoritesDisk
    let store = AppStore()
    let effects = FavoritesEffects()

    init(test: XCTestCase, data: FavoritesHostData = FavoritesHostData()) throws {
      self.data = data
      root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "favorites-hosted-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      disk = try FavoritesDisk(root: root)
      store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: false)
      let store = store
      let root = root
      test.addTeardownBlock {
        await store.favorites.drain()
        try? FileManager.default.removeItem(at: root)
      }
    }

    func install(
      snapshot: @escaping @Sendable () async throws -> FavoriteSnapshot,
      authorization: (@Sendable () async throws -> AccessCredential)? = nil,
      resolve: (@Sendable (FavoriteLocator) async throws -> SearchLocation)? = nil,
      action: (@Sendable (Bool) async throws -> Void)? = nil
    ) {
      let effects = effects
      let data = data
      store.favorites.installTestServices(
        FavoritesServices(
          disk: disk,
          authorization: {
            if let authorization { return try await authorization() }
            return await effects.authorize()
          },
          snapshot: { _ in
            _ = await effects.fetched()
            return try await snapshot()
          },
          resolve: { locator, _ in
            if let resolve { return try await resolve(locator) }
            return try await data.location(locator)
          },
          action: { desired, _, _, _, requireCurrent in
            try await requireCurrent()
            await effects.changed(desired)
            try await action?(desired)
            try await requireCurrent()
          }))
    }

    func context() throws -> AccountSearchContext { try XCTUnwrap(store.searchContext()) }
  }
#endif
