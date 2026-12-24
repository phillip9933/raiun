#if DEBUG
  import Foundation
  import RaiunCore
  import UIKit
  import XCTest

  @testable import Raiun

  @MainActor
  private final class AssertionDriver {
    private let refusesAssertion: Bool
    var expirations: [ActiveTransferContinuation.Expiration] = []
    var ended: [UIBackgroundTaskIdentifier] = []
    var ownerScene: AppLockSceneState.ID?

    init(refusesAssertion: Bool = false) {
      self.refusesAssertion = refusesAssertion
    }

    func makeContinuation() -> ActiveTransferContinuation {
      ActiveTransferContinuation(
        driver: .init(
          begin: { [self] expiration in
            expirations.append(expiration)
            return refusesAssertion
              ? .invalid : UIBackgroundTaskIdentifier(rawValue: expirations.count)
          },
          end: { [self] identifier in ended.append(identifier) }))
    }
  }

  private actor HeldManualUpload: FileUploadTransport, HTTPTransport {
    private let holdHead: Bool
    private(set) var methods: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var released = false

    init(holdHead: Bool) {
      self.holdHead = holdHead
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      methods.append("HEAD")
      if holdHead { await hold() }
      return HTTPResponse(status: 404, body: Data(), url: request.url)
    }

    func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
      async throws -> FileUploadResponse
    {
      XCTFail("Manual upload must use the guarded start.")
      throw CancellationError()
    }

    func upload(
      _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
      start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
    ) async throws -> FileUploadResponse {
      let start = try XCTUnwrap(start)
      try await start()
      methods.append("PUT")
      if !holdHead { await hold() }
      return FileUploadResponse(url: try XCTUnwrap(request.url), status: 201, receivedBytes: 0)
    }

    private func hold() async {
      guard !released else { return }
      await withCheckedContinuation { held.append($0) }
    }

    func release() {
      released = true
      for continuation in held { continuation.resume() }
      held.removeAll()
    }
  }

  private actor HeldOrdinaryDownload: FileDownloadTransport {
    private var responseGate: CheckedContinuation<Void, Never>?
    private var bodyGate: CheckedContinuation<Void, Never>?
    private var responseReleased = false
    private var bodyReleased = false
    private(set) var entered = false
    private(set) var accepted = false

    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      entered = true
      if !responseReleased { await withCheckedContinuation { responseGate = $0 } }
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200, headers: ["ETag": "\"v1\"", "Content-Length": "4"]))
      accepted = true
      if !bodyReleased { await withCheckedContinuation { bodyGate = $0 } }
      try await consume(Data("data".utf8))
    }

    func releaseResponse() {
      responseReleased = true
      responseGate?.resume()
      responseGate = nil
    }

    func releaseBody() {
      bodyReleased = true
      bodyGate?.resume()
      bodyGate = nil
    }
  }

  @MainActor
  final class ActiveTransferContinuationTests: XCTestCase {
    func testLastParticipantEndsAssertionAndStaleExpirationCannotCancelNextTransfer() throws {
      let driver = AssertionDriver()
      let continuation = driver.makeContinuation()
      var cancelled: [String] = []
      try continuation.begin("first") { cancelled.append("first") }
      try continuation.begin("second") { cancelled.append("second") }
      XCTAssertEqual(driver.expirations.count, 1)
      continuation.end("first")
      XCTAssertTrue(driver.ended.isEmpty)
      continuation.end("second")
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])

      try continuation.begin("third") { cancelled.append("third") }
      driver.expirations[0]()
      XCTAssertTrue(cancelled.isEmpty)
      driver.expirations[1]()
      XCTAssertEqual(cancelled, ["third"])
      XCTAssertEqual(driver.ended, [.init(rawValue: 1), .init(rawValue: 2)])
      continuation.end("third")
      XCTAssertEqual(driver.ended.count, 2)
    }

    #if RAIUN_VAULT_LINKED
      func testVaultCameraAssertionExpiresOnceAndDoesNotLeakToNextFile() async throws {
        let driver = AssertionDriver()
        let lease = VaultCameraContinuation(runtime: driver.makeContinuation())
        var stopped: [Int] = []
        try lease.begin(eligible: { true }, cancel: { stopped.append(1) })
        XCTAssertTrue(lease.leaveForeground())
        XCTAssertTrue(stopped.isEmpty)
        let first = try XCTUnwrap(driver.expirations.first)
        first()
        XCTAssertEqual(stopped, [1])
        XCTAssertEqual(driver.ended.count, 1)
        lease.finish()
        try lease.begin(eligible: { true }, cancel: { stopped.append(2) })
        first()
        XCTAssertEqual(stopped, [1])
        lease.finish()
        XCTAssertEqual(driver.ended.count, 2)
        XCTAssertFalse(lease.leaveForeground())
      }

      func testVaultCameraAssertionRequiresPermissionAtDeparture() async throws {
        let driver = AssertionDriver()
        let lease = VaultCameraContinuation(runtime: driver.makeContinuation())
        var stopped = 0
        try lease.begin(eligible: { false }, cancel: { stopped += 1 })
        XCTAssertFalse(lease.leaveForeground())
        XCTAssertTrue(driver.expirations.isEmpty)
        try lease.begin(
          eligible: { driver.ended.isEmpty && driver.expirations.isEmpty },
          cancel: { stopped += 1 })
        XCTAssertFalse(lease.leaveForeground())
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(driver.ended.count, 1)
        let denied = AssertionDriver(refusesAssertion: true)
        let refused = VaultCameraContinuation(runtime: denied.makeContinuation())
        try refused.begin(eligible: { true }, cancel: { stopped += 1 })
        XCTAssertFalse(refused.leaveForeground())
        XCTAssertEqual(stopped, 1)
      }

      func testExplicitLockCancelsRetiringVaultCameraTransferImmediately() async throws {
        let driver = AssertionDriver()
        let lease = VaultCameraContinuation(runtime: driver.makeContinuation())
        var stopped = 0
        try lease.begin(eligible: { true }, cancel: { stopped += 1 })
        XCTAssertTrue(lease.leaveForeground())
        lease.cancel()
        lease.cancel()
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(driver.ended.count, 1)
      }
    #endif

    func testExpirationCancelsSubmittedTransferAndPreservesUncertainResult() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, source) = try enqueue(driver, holdHead: false)
      try await waitUntil { await backend.methods == ["HEAD", "PUT"] }
      XCTAssertEqual(driver.expirations.count, 1)
      let expire = try XCTUnwrap(driver.expirations.first)
      let scene = try XCTUnwrap(driver.ownerScene)
      let access = library.accessController
      access.sceneChanged(scene, to: .background, at: ProcessInfo.processInfo.systemUptime)
      XCTAssertFalse(access.sceneIsActive(scene))
      XCTAssertTrue(driver.ended.isEmpty)
      expire()
      XCTAssertEqual(
        driver.ended, [.init(rawValue: 1)], "Expiration ends the assertion synchronously.")
      await backend.release()
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      XCTAssertEqual(library.transfers.first?.canClearHistory, false)
      XCTAssertTrue(library.message?.contains("server may have saved") == true)
      XCTAssertTrue(library.uploadProgress.isEmpty)
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
      XCTAssertEqual(driver.ended.count, 1)
      let methods = await backend.methods
      XCTAssertEqual(methods, ["HEAD", "PUT"])
    }

    func testAppLockSealCancelsTransferAndEndsAssertionBeforeDrain() async throws {
      let driver = AssertionDriver()
      let (library, backend, _, _) = try enqueue(driver, holdHead: false)
      try await waitUntil { await backend.methods == ["HEAD", "PUT"] }
      let expire = try XCTUnwrap(driver.expirations.first)
      library.accessController.lock()
      let drain = library.sealForAppLock()

      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
      XCTAssertTrue(library.transfers.isEmpty)
      expire()
      await backend.release()
      await drain.wait()

      XCTAssertEqual(driver.ended.count, 1)
      let methods = await backend.methods
      XCTAssertEqual(methods, ["HEAD", "PUT"])
    }

    func testOwnerSceneLosingForegroundDuringPreflightNeverStartsPUTOrAssertion() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, _) = try enqueue(driver, holdHead: true)
      try await waitUntil { await backend.methods == ["HEAD"] }
      XCTAssertTrue(driver.expirations.isEmpty)
      let scene = try XCTUnwrap(driver.ownerScene)
      let access = library.accessController
      let time = ProcessInfo.processInfo.systemUptime
      let otherScene = access.registerScene(state: .active, at: time)
      access.sceneChanged(scene, to: .inactive, at: time)
      XCTAssertTrue(access.sceneIsActive(otherScene))
      XCTAssertFalse(access.sceneIsActive(scene))
      await backend.release()
      await library.waitForAccountTask(id)

      XCTAssertTrue(driver.expirations.isEmpty)
      XCTAssertTrue(driver.ended.isEmpty)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      XCTAssertNil(library.message)
      let methods = await backend.methods
      XCTAssertEqual(methods, ["HEAD"])
    }

    func testAcceptedDownloadContinuesAfterItsSceneBackgroundsAndEndsAfterCompletion() async throws
    {
      let driver = AssertionDriver()
      let (library, backend, id, access, scene) = try enqueueDownload(driver)
      try await waitUntil { await backend.entered }
      XCTAssertTrue(driver.expirations.isEmpty, "Waiting for response headers owns no assertion.")
      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      XCTAssertEqual(driver.expirations.count, 1)
      access.sceneChanged(scene, to: .background, at: ProcessInfo.processInfo.systemUptime)
      XCTAssertTrue(driver.ended.isEmpty)
      await backend.releaseBody()
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertEqual(library.offline.count, 1)
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
    }

    func testUnscopedDownloadRetainsForegroundBehaviorWithoutAssertion() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, _, _) = try enqueueDownload(driver, scoped: false)
      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      XCTAssertTrue(driver.expirations.isEmpty)
      await backend.releaseBody()
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertEqual(library.offline.count, 1)
    }

    func testRefusedContinuationKeepsAcceptedDownloadInForeground() async throws {
      let driver = AssertionDriver(refusesAssertion: true)
      let (library, backend, id, access, scene) = try enqueueDownload(driver)
      try await waitUntil { await backend.entered }
      XCTAssertTrue(access.sceneIsActive(scene))
      XCTAssertTrue(driver.expirations.isEmpty)

      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      XCTAssertEqual(driver.expirations.count, 1)
      XCTAssertTrue(driver.ended.isEmpty)
      XCTAssertTrue(library.offline.isEmpty)

      // A late expiration for the refused assertion must not cancel the foreground GET.
      try XCTUnwrap(driver.expirations.first)()
      await backend.releaseBody()
      await library.waitForAccountTask(id)

      XCTAssertTrue(access.sceneIsActive(scene))
      XCTAssertEqual(library.transfers.first?.id, id)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertEqual(library.offline.count, 1)
      XCTAssertEqual(driver.expirations.count, 1)
      XCTAssertTrue(driver.ended.isEmpty)
    }

    func testDownloadExpirationCancelsBeforeOfflinePublication() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, _, _) = try enqueueDownload(driver)
      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      try XCTUnwrap(driver.expirations.first)()
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
      await backend.releaseBody()
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      XCTAssertTrue(library.offline.isEmpty)
      XCTAssertEqual(driver.ended.count, 1)
    }

    func testBackgroundedOwnerDoesNotBorrowAnotherScenesAdmissionForDownloadAssertion() async throws
    {
      let driver = AssertionDriver()
      let (library, backend, id, access, scene) = try enqueueDownload(driver)
      try await waitUntil { await backend.entered }
      _ = access.registerScene(state: .active, at: ProcessInfo.processInfo.systemUptime)
      access.sceneChanged(scene, to: .background, at: ProcessInfo.processInfo.systemUptime)
      access.sceneChanged(scene, to: .active, at: ProcessInfo.processInfo.systemUptime)
      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      XCTAssertTrue(driver.expirations.isEmpty, "A new revision is not the original active scene.")
      await backend.releaseBody()
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertTrue(driver.ended.isEmpty)
    }

    func testDownloadAccountRevocationEndsAssertionBeforeAsynchronousDrain() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, _, _) = try enqueueDownload(driver)
      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      let removal = Task {
        await library.cancelAll(accountID: "22222222-2222-4222-8222-222222222222")
      }
      try await waitUntil { !library.isAccountAdmitted("22222222-2222-4222-8222-222222222222") }
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
      await backend.releaseBody()
      await removal.value
      await library.waitForAccountTask(id)
      XCTAssertTrue(library.offline.isEmpty)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      XCTAssertEqual(driver.ended.count, 1)
    }

    func testUploadAccountRevocationEndsAssertionBeforeAsynchronousDrain() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, source) = try enqueue(driver, holdHead: false)
      try await waitUntil { await backend.methods == ["HEAD", "PUT"] }
      let accountID = "11111111-1111-4111-8111-111111111111"
      let removal = Task { await library.cancelAll(accountID: accountID) }
      try await waitUntil { !library.isAccountAdmitted(accountID) }
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
      await backend.release()
      await removal.value
      let revoked = try XCTUnwrap(library.transfers.first { $0.id == id })
      XCTAssertEqual(revoked.status, .cancelled)
      XCTAssertFalse(revoked.canClearHistory)
      XCTAssertTrue(library.message?.contains("server may have saved") == true)
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
      XCTAssertEqual(driver.ended.count, 1)
    }

    func testAccountRefreshRevokesSubmittedUploadBeforeHistoryDisappears() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, source) = try enqueue(driver, holdHead: false, restoreFirst: true)
      try await waitUntil { await backend.methods == ["HEAD", "PUT"] }
      XCTAssertNotNil(library.uploadProgress[id])
      try library.restore(accounts: [])
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertNil(library.uploadProgress[id])
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
      await backend.release()
      await library.waitForAccountTask(id)
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertEqual(driver.ended.count, 1)
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    }

    func testUploadAccountRevocationReleasesOnlyItsMembershipBeforeDrain() async throws {
      let driver = AssertionDriver()
      let (library, backend, id, source) = try enqueue(driver, holdHead: false)
      try await waitUntil { await backend.methods == ["HEAD", "PUT"] }
      let server = URL(string: "https://cloud.example.invalid")!
      let otherAccount = SavedAccount(
        id: "33333333-3333-4333-8333-333333333333", server: server,
        username: "other", displayName: "Other synthetic")
      let space = CloudSpace(
        id: "personal", name: "Personal",
        davRoot: server.appendingPathComponent("dav/spaces/personal", isDirectory: true),
        rootItemID: "root")
      let access = library.accessController
      let scene = try XCTUnwrap(driver.ownerScene)
      library.admit(otherAccount.id)
      let otherID = try XCTUnwrap(
        library.upload(
          source: source, name: "other.txt",
          destination: space.davRoot.appendingPathComponent("other.txt"), space: space,
          account: otherAccount, manualUploadIsCurrent: { access.sceneIsActive(scene) },
          credential: { .bearer("synthetic-only") }))
      try await waitUntil { await backend.methods == ["HEAD", "PUT", "HEAD", "PUT"] }
      let accountID = "11111111-1111-4111-8111-111111111111"
      let removal = Task { await library.cancelAll(accountID: accountID) }
      try await waitUntil { !library.isAccountAdmitted(accountID) }
      XCTAssertTrue(driver.ended.isEmpty, "The other account still owns the assertion.")
      await backend.release()
      await removal.value
      await library.waitForAccountTask(otherID)
      let revoked = try XCTUnwrap(library.transfers.first { $0.id == id })
      XCTAssertEqual(revoked.status, .cancelled)
      XCTAssertFalse(revoked.canClearHistory)
      XCTAssertEqual(library.transfers.first { $0.id == otherID }?.status, .completed)
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
    }

    func testDownloadLockSealEndsAssertionBeforeDrainAndCannotPublishLateBody() async throws {
      let driver = AssertionDriver()
      let (library, backend, _, access, _) = try enqueueDownload(driver)
      await backend.releaseResponse()
      try await waitUntil { await backend.accepted }
      access.lock()
      let drain = library.sealForAppLock()
      XCTAssertEqual(driver.ended, [.init(rawValue: 1)])
      await backend.releaseBody()
      await drain.wait()
      XCTAssertTrue(library.offline.isEmpty)
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertEqual(driver.ended.count, 1)
    }

    private func enqueueDownload(
      _ driver: AssertionDriver, scoped: Bool = true
    ) throws -> (FileLibrary, HeldOrdinaryDownload, String, AppLockController, AppLockSceneState.ID)
    {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let server = URL(string: "https://cloud.example.invalid")!
      let account = SavedAccount(
        id: "22222222-2222-4222-8222-222222222222", server: server, username: "synthetic",
        displayName: "Synthetic")
      let space = CloudSpace(
        id: "personal", name: "Personal",
        davRoot: server.appendingPathComponent("dav/spaces/personal", isDirectory: true),
        rootItemID: "root")
      let item = CloudItem(
        id: "file", name: "synthetic.txt",
        url: space.davRoot.appendingPathComponent("synthetic.txt"),
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
      let request = try OpenCloudClient(
        account: CloudAccount(id: account.id, server: server, displayName: "Synthetic")
      ).downloadRequest(for: item, in: space, credential: .bearer("synthetic-only"))
      let backend = HeldOrdinaryDownload()
      let access = AppLockController.hostedReadyDisabled()
      let scene = access.registerScene(state: .active, at: ProcessInfo.processInfo.systemUptime)
      let revision = try XCTUnwrap(access.ownerSceneRevision(scene))
      let library = FileLibrary(
        access: access, storageRoot: root, downloader: FileDownloader(transport: backend),
        transferContinuation: driver.makeContinuation())
      library.admit(account.id)
      library.selectAccount(account.id)
      let continuationIsCurrent: @MainActor @Sendable () -> Bool = {
        access.ownerSceneRevision(scene) == revision
      }
      library.download(
        item: item, space: space, account: account, request: request,
        continuationIsCurrent: scoped ? continuationIsCurrent : nil)
      let id = try XCTUnwrap(library.transfers.first?.id)
      addTeardownBlock {
        await backend.releaseResponse()
        await backend.releaseBody()
        await library.cancelAll(accountID: account.id)
        try FileManager.default.removeItem(at: root)
      }
      return (library, backend, id, access, scene)
    }

    private func enqueue(
      _ driver: AssertionDriver, holdHead: Bool, restoreFirst: Bool = false
    ) throws -> (FileLibrary, HeldManualUpload, String, URL) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let source = root.appendingPathComponent("synthetic.txt")
      try Data("data".utf8).write(to: source)
      let server = URL(string: "https://cloud.example.invalid")!
      let account = SavedAccount(
        id: "11111111-1111-4111-8111-111111111111", server: server,
        username: "synthetic", displayName: "Synthetic")
      let space = CloudSpace(
        id: "personal", name: "Personal",
        davRoot: server.appendingPathComponent("dav/spaces/personal", isDirectory: true),
        rootItemID: "root")
      let backend = HeldManualUpload(holdHead: holdHead)
      let access = AppLockController.hostedReadyDisabled()
      let scene = access.registerScene(state: .active, at: ProcessInfo.processInfo.systemUptime)
      driver.ownerScene = scene
      let library = FileLibrary(
        access: access, storageRoot: root,
        uploader: FileUploader(transport: backend, preflight: backend),
        transferContinuation: driver.makeContinuation())
      addTeardownBlock {
        await backend.release()
        await library.cancelAll(accountID: account.id)
        try FileManager.default.removeItem(at: root)
      }
      if restoreFirst {
        try library.restore(accounts: [account])
      } else {
        library.admit(account.id)
      }
      let id = try XCTUnwrap(
        library.upload(
          source: source, name: "uploaded.txt",
          destination: space.davRoot.appendingPathComponent("uploaded.txt"), space: space,
          account: account, manualUploadIsCurrent: { access.sceneIsActive(scene) },
          credential: { .bearer("synthetic-only") }))
      return (library, backend, id, source)
    }

    private func waitUntil(_ predicate: @MainActor () async -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(5)
      while !(await predicate()) {
        guard ContinuousClock.now < deadline else {
          XCTFail("Synthetic upload did not reach the expected state.")
          throw URLError(.timedOut)
        }
        try await Task.sleep(for: .milliseconds(10))
      }
    }
  }
#endif
