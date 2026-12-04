#if DEBUG
  import Foundation
  import QuickLook
  import UIKit
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class FileVersionPreviewTests: XCTestCase {
    func testExactCapturedSelectionAndHistoricalBytesEligibility() throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let version = self.version()
      let selected = try FileVersionPreviewSelection(
        context: context, listing: h.listing(versions: [version]), version: version)
      XCTAssertEqual(selected.target.item.size, 2)
      XCTAssertEqual(selected.target.item.etag, "\"older\"")
      XCTAssertEqual(selected.target.item.url, context.item.url)
      XCTAssertEqual(selected.target.item.name, context.item.name)
      XCTAssertEqual(selected.context.item.size, 42)
      for bad in [
        h.listing(accountID: "other", versions: [version]),
        h.listing(versions: []), h.listing(versions: [version, version]),
        h.listing(versions: [version, self.version(tag: "\"changed\"")]),
        h.listing(item: h.file(etag: "\"changed\""), versions: [version]),
      ] {
        XCTAssertThrowsError(
          try FileVersionPreviewSelection(context: context, listing: bad, version: version))
      }
      for bad in [
        self.version(size: nil), self.version(size: -1),
        self.version(size: PreviewFiles.maximumBytes + 1), self.version(tag: nil),
        self.version(tag: "W/\"older\""), self.version(tag: "unquoted"),
      ] {
        XCTAssertFalse(FileVersionPreviewSelection.eligible(bad, item: h.item))
      }
      let first = self.version(id: "caf\u{e9}")
      XCTAssertThrowsError(
        try FileVersionPreviewSelection(
          context: context, listing: h.listing(versions: [first]),
          version: self.version(id: "cafe\u{301}")))
    }

    func testHandoffConsumesOnlyAfterDismissalAndNeverRevivesAfterScopeOrSceneLoss() throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let selected = try FileVersionPreviewSelection(
        context: context, listing: h.listing(versions: [version()]), version: version())
      let owner = FileVersionPreviewHandoff()
      let first = try owner.stage(selected, store: h.store, active: true)
      XCTAssertTrue(owner.current(first))
      XCTAssertEqual(owner.consume(store: h.store, active: true)?.id, first)
      XCTAssertNil(owner.consume(store: h.store, active: true))
      owner.invalidate()
      XCTAssertFalse(owner.current(first))
      let second = try owner.stage(selected, store: h.store, active: true)
      XCTAssertNotEqual(first, second)
      XCTAssertFalse(owner.current(first))
      XCTAssertNil(owner.consume(store: h.store, active: false))
      XCTAssertFalse(owner.current(second))
      let third = try owner.stage(selected, store: h.store, active: true)
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: false)
      XCTAssertNil(owner.consume(store: h.store, active: true))
      XCTAssertFalse(owner.current(third))
      XCTAssertThrowsError(try owner.stage(selected, store: h.store, active: true)) {
        XCTAssertEqual($0 as? OnlinePreviewError, .unavailable)
      }
      let currentContext = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let currentSelection = try FileVersionPreviewSelection(
        context: currentContext, listing: h.listing(versions: [version()]), version: version())
      let fourth = try owner.stage(currentSelection, store: h.store, active: true)
      XCTAssertTrue(owner.current(fourth))
      owner.invalidatePending()
      XCTAssertNil(owner.consume(store: h.store, active: true))
      XCTAssertFalse(owner.current(fourth))
    }

    func testSampleMetadataFixtureCannotStageAuthorizeOrCreateTemporaryBytes() throws {
      let h = FileVersionsTestHarness()
      h.store.adoptUITest(account: h.account, space: h.space, items: [h.item], sampleMode: true)
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let selected = try FileVersionPreviewSelection(
        context: context, listing: h.listing(versions: [version()]), version: version())
      XCTAssertThrowsError(
        try FileVersionPreviewHandoff().stage(selected, store: h.store, active: true))
      h.store.previewVersion(selected, current: { true })
      XCTAssertFalse(h.store.onlinePreview.busy)
      XCTAssertEqual(
        h.store.onlinePreview.failure, OnlinePreviewError.sampleAccount.localizedDescription)
      XCTAssertTrue(h.store.library.offline.isEmpty)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.recents.entries.isEmpty)
    }

    func testActualPreparedPlanYieldsConditionalRevisionGETAndRejectsLateReadiness() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let selected = try FileVersionPreviewSelection(
        context: context, listing: h.listing(versions: [version()]), version: version())
      let plan = try await self.plan(for: selected)
      let request = try await h.store.checkedVersionPreviewRequest(
        selected, credential: .bearer("synthetic"), current: { true }, prepare: { _ in plan })
      XCTAssertEqual(request.httpMethod, "GET")
      XCTAssertTrue(try XCTUnwrap(request.url).path.hasSuffix("/v/1700000000"))
      XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"older\"")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
      for scopeChange in [false, true] {
        let gate = FileVersionsTestGate<FileVersionContentPlan>()
        addTeardownBlock { await gate.release(plan) }
        let authority = VersionPreviewAuthority()
        let work = Task {
          try await h.store.checkedVersionPreviewRequest(
            selected, credential: .bearer("synthetic"), current: { authority.current },
            prepare: { _ in await gate.value() })
        }
        try await fileVersionsWait { await gate.hasEntered() }
        if scopeChange {
          h.store.publishRelocationItems(
            [h.file(etag: "\"changed\"")], generation: h.store.contextGeneration)
        } else {
          authority.current = false
        }
        await gate.release(plan)
        do {
          _ = try await work.value
          XCTFail("Retired HEAD readiness returned a GET")
        } catch { XCTAssertEqual(error as? OnlinePreviewError, .unavailable) }
      }
    }

    func testHistoricalBodyUsesSharedOwnerAndExactCancellationTicket()
      async throws
    {
      let data = FavoritesHostData()
      let store = AppStore()
      let item = CloudItem(
        id: "file", name: data.item.name, url: data.item.url, isFolder: false,
        size: 12, modifiedAt: nil, etag: "\"v1\"")
      store.adoptUITest(account: data.account, space: data.space, items: [item], sampleMode: false)
      let context = try XCTUnwrap(store.fileVersionsContext(for: item))
      let selected = try FileVersionPreviewSelection(
        context: context,
        listing: FileVersionListing(
          accountID: data.accountID, space: data.space, item: item, versions: [version()]),
        version: version())
      let plan = try await self.plan(for: selected)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let library = FileLibrary(storageRoot: root)
      library.admit(data.accountID)
      let files = try PreviewFiles(root: root)
      let model = OnlinePreviewModel()
      let driver = PreviewLifecycleDriver()
      let presenter = driver.presenter()
      let backend = HistoricalPreviewBody()
      addTeardownBlock {
        await backend.release()
        await MainActor.run { model.cancel() }
        await model.drain()
        try FileManager.default.removeItem(at: root)
      }
      try model.start(
        target: selected.target, library: library, admission: UUID(), current: { true },
        accountCurrent: { true },
        services: {
          OnlinePreviewServices(
            files: files, authorization: { .bearer("synthetic") },
            checkedRequest: { _, _, credential in
              try plan.downloadRequest(credential: credential)
            },
            downloader: FileDownloader(transport: backend), presenter: presenter)
        }, onPresented: { _ in })
      try await fileVersionsWait { await backend.entered() }
      model.cancel(targetID: UUID())
      await backend.release()
      try await fileVersionsWait { !driver.controllers.isEmpty }
      let controller = try XCTUnwrap(driver.controllers.first)
      let url = try XCTUnwrap(
        controller.dataSource?.previewController(controller, previewItemAt: 0).previewItemURL)
      XCTAssertEqual(try Data(contentsOf: url), Data("ok".utf8))
      driver.appeared()
      XCTAssertTrue(model.busy)
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
      XCTAssertTrue(library.offline.isEmpty)
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("Offline").path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("transfers.json").path))
      XCTAssertTrue(store.recents.entries.isEmpty)
      model.cancel(targetID: selected.id)
      await model.drain()
      XCTAssertFalse(model.busy)
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
      XCTAssertFalse(model.cleanupRequired)
    }

    private func version(id: String = "1700000000", size: Int64? = 2, tag: String? = "\"older\"")
      -> RemoteFileVersion
    { RemoteFileVersion(id: id, modifiedAt: nil, size: size, etag: tag) }

    private func plan(for selected: FileVersionPreviewSelection) async throws
      -> FileVersionContentPlan
    {
      let context = selected.context
      let account = context.session.account
      let cloud = CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName)
      let graph = HTTPResponse(
        status: 200,
        body: try JSONSerialization.data(withJSONObject: [
          "value": [
            [
              "id": context.space.id, "name": context.space.name,
              "root": [
                "id": context.space.rootItemID,
                "webDavUrl": context.space.davRoot.absoluteString,
              ],
            ]
          ]
        ]))
      func row(_ url: String, id: String, folder: Bool, length: Int64, tag: String) -> String {
        """
        <d:response><d:href>\(url)</d:href><d:propstat><d:prop><oc:fileid>\(id)</oc:fileid>
        <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
        <d:getcontentlength>\(length)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
        <d:getcontenttype>text/plain</d:getcontenttype><v:integrity-id/></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
      }
      func response(_ rows: String) -> HTTPResponse {
        HTTPResponse(
          status: 207,
          body: Data(
            """
            <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
            \(rows)</d:multistatus>
            """.utf8))
      }
      let parent = row(
        context.space.davRoot.absoluteString, id: context.space.rootItemID,
        folder: true, length: 0, tag: "&quot;root&quot;")
      let file = row(
        context.item.url.absoluteString, id: context.item.id, folder: false,
        length: context.item.size!, tag: context.item.etag!)
      let history = row(
        "1700000000", id: "revision", folder: false, length: 2, tag: "&quot;older&quot;")
      return try await FileVersionContentClient(
        account: cloud,
        inventoryTransport: HistoricalPreviewInventory([
          graph, response(parent + file), response(history),
        ]),
        headTransport: HistoricalPreviewHead()
      )
      .prepare(selected.version, from: selected.listing, credential: .bearer("synthetic"))
    }
  }

  @MainActor
  private final class VersionPreviewAuthority { var current = true }

  private actor HistoricalPreviewInventory: HTTPTransport {
    private var responses: [HTTPResponse]
    init(_ responses: [HTTPResponse]) { self.responses = responses }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      guard !responses.isEmpty else { throw CloudError.network }
      return responses.removeFirst()
    }
  }

  private struct HistoricalPreviewHead: FileDownloadTransport {
    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200,
          headers: ["ETag": "\"older\"", "Content-Length": "2"]))
    }
  }

  private actor HistoricalPreviewBody: FileDownloadTransport {
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?
    func entered() -> Bool { started }
    func release() {
      continuation?.resume()
      continuation = nil
    }
    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200,
          headers: ["ETag": "\"older\"", "Content-Length": "2"]))
      started = true
      await withCheckedContinuation { continuation = $0 }
      try await consume(Data("ok".utf8))
    }
  }
#endif
