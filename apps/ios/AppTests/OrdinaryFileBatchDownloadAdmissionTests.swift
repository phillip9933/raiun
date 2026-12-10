#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  private actor HeldBatchDownload: FileDownloadTransport {
    private var held: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func receive(
      _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200, headers: ["ETag": "\"v1\"", "Content-Length": "4"]))
      entered = true
      if !released { await withCheckedContinuation { held = $0 } }
      try await consume(Data("data".utf8))
    }
    func release() {
      released = true
      held?.resume()
      held = nil
    }
  }

  @MainActor
  private final class BatchAdmissionState {
    var valid = true
    var statuses: [TransferEntry.Status] = []
    func require() throws { if !valid { throw CancellationError() } }
  }

  @MainActor
  final class OrdinaryFileBatchDownloadAdmissionTests: XCTestCase {
    func testChangedScopeBeforeTaskEntryNeverStartsGETAndSettlesOnce() async throws {
      let (library, backend, account, space, item, request) = try fixture()
      let state = BatchAdmissionState()
      let id = try XCTUnwrap(
        library.download(
          item: item, space: space, account: account, request: request,
          requireCurrent: { try state.require() }, onSettled: { state.statuses.append($0) }))
      state.valid = false
      await library.waitForAccountTask(id)
      let entered = await backend.entered
      XCTAssertFalse(entered)
      XCTAssertEqual(state.statuses, [.cancelled])
      XCTAssertTrue(library.offline.isEmpty)
    }

    func testChangedScopeAfterResponseCannotCommitALateBody() async throws {
      let (library, backend, account, space, item, request) = try fixture()
      let state = BatchAdmissionState()
      let id = try XCTUnwrap(
        library.download(
          item: item, space: space, account: account, request: request,
          requireCurrent: { try state.require() }, onSettled: { state.statuses.append($0) }))
      try await wait { await backend.entered }
      state.valid = false
      await backend.release()
      await library.waitForAccountTask(id)
      XCTAssertEqual(state.statuses, [.cancelled])
      XCTAssertTrue(library.offline.isEmpty)
    }

    func testDuplicateDownloadReturnsNoOwnedUUIDOrForeignCompletionReceipt() async throws {
      let (library, backend, account, space, item, request) = try fixture()
      let state = BatchAdmissionState()
      let id = try XCTUnwrap(
        library.download(item: item, space: space, account: account, request: request))
      try await wait { await backend.entered }
      XCTAssertNil(
        library.download(
          item: item, space: space, account: account, request: request,
          onSettled: { state.statuses.append($0) }))
      XCTAssertTrue(state.statuses.isEmpty)
      library.cancel(id)
      await backend.release()
      await library.waitForAccountTask(id)
      XCTAssertTrue(state.statuses.isEmpty)
    }

    private func fixture() throws -> (
      FileLibrary, HeldBatchDownload, SavedAccount, CloudSpace, CloudItem, URLRequest
    ) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let account = SavedAccount(
        id: "11111111-1111-4111-8111-111111111111",
        server: URL(string: "https://cloud.example.invalid")!,
        username: "synthetic", displayName: "Synthetic")
      let space = CloudSpace(
        id: "personal", name: "Personal",
        davRoot: account.server.appendingPathComponent("dav/spaces/personal/"),
        rootItemID: "root")
      let item = CloudItem(
        id: "file", name: "synthetic.txt",
        url: space.davRoot.appendingPathComponent("synthetic.txt"),
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
      let request = try OpenCloudClient(
        account: CloudAccount(
          id: account.id, server: account.server, displayName: account.displayName
        )
      ).downloadRequest(for: item, in: space, credential: .bearer("synthetic-only"))
      let backend = HeldBatchDownload()
      let library = FileLibrary(storageRoot: root, downloader: FileDownloader(transport: backend))
      library.admit(account.id)
      library.selectAccount(account.id)
      addTeardownBlock {
        await backend.release()
        await library.cancelAll(accountID: account.id)
        try FileManager.default.removeItem(at: root)
      }
      return (library, backend, account, space, item, request)
    }

    private func wait(_ predicate: @MainActor () async -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(3)
      while !(await predicate()) {
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
  }
#endif
