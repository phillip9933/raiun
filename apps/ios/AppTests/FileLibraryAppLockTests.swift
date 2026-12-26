#if DEBUG
  import Darwin
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  private actor SealedLibraryUpload: FileUploadTransport, HTTPTransport {
    private var held: Bool
    let beforeAcknowledgement: @Sendable () throws -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var progress: (@Sendable (FileUploadProgress) async -> Void)?
    private(set) var methods: [String] = []
    var entered: Bool { progress != nil }

    init(held: Bool = false, beforeAcknowledgement: @escaping @Sendable () throws -> Void = {}) {
      self.held = held
      self.beforeAcknowledgement = beforeAcknowledgement
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      methods.append(request.httpMethod!)
      return HTTPResponse(status: 404, body: Data(), url: request.url)
    }

    func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
      async throws -> FileUploadResponse
    {
      try await upload(
        request, from: source, maximumResponseBytes: maximumResponseBytes, progress: { _ in })
    }

    func upload(
      _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
      progress: @escaping @Sendable (FileUploadProgress) async -> Void
    ) async throws -> FileUploadResponse {
      methods.append(request.httpMethod!)
      self.progress = progress
      if held { await withCheckedContinuation { continuation = $0 } }
      try beforeAcknowledgement()
      return FileUploadResponse(url: request.url!, status: 201, receivedBytes: 0)
    }

    func emit(_ count: Int64) async { await progress?(FileUploadProgress(sent: count, total: 4)) }
    func release() {
      held = false
      continuation?.resume()
      continuation = nil
    }
  }

  private actor SealedLibraryDownload: FileDownloadTransport {
    private var held: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    init(held: Bool = true) { self.held = held }

    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200, headers: ["ETag": "\"v1\"", "Content-Length": "4"]))
      entered = true
      if held { await withCheckedContinuation { continuation = $0 } }
      try await consume(Data("data".utf8))
    }

    func release() {
      held = false
      continuation?.resume()
      continuation = nil
    }
  }

  @MainActor
  private final class SealedLibraryState {
    var entered = false
    var finished = false
    var calls = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func hold() async {
      entered = true
      guard !released else { return }
      await withCheckedContinuation { continuation = $0 }
    }
    func token() async -> AccessCredential {
      await hold()
      return .bearer("synthetic-only")
    }
    func release() {
      released = true
      continuation?.resume()
      continuation = nil
    }
  }

  @MainActor
  final class FileLibraryAppLockTests: XCTestCase {
    private enum FixtureError: Error { case cleanup, timeout }
    private let accountA = "11111111-1111-4111-8111-111111111111"
    private let accountB = "22222222-2222-4222-8222-222222222222"

    func testUnconfiguredControllerCannotCreateFilesOrDefaultToDisabled() throws {
      let root = try temporaryRoot().appendingPathComponent("not-created")
      let library = FileLibrary(access: AppLockController(), storageRoot: root)
      let calls = SealedLibraryState()
      library.admit(accountA)
      library.selectAccount(accountA)
      XCTAssertThrowsError(try library.restore(accounts: [account(accountA)]))
      XCTAssertNil(library.enqueueAccountTask(accountID: accountA) { calls.calls += 1 })
      XCTAssertNil(
        enqueue(
          library, source: root.appendingPathComponent("source.txt"),
          credential: {
            calls.calls += 1
            return .bearer("synthetic")
          }, sourceFinished: { calls.calls += 1 }))
      library.download(
        item: item(), space: space(), account: account(accountA), request: try request())
      XCTAssertFalse(library.isAccountAdmitted(accountA))
      XCTAssertEqual(calls.calls, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testAccountTaskTerminalCallbackRunsOnceForSuccessAndPrestartSeal() async throws {
      for sealBeforeEntry in [false, true] {
        let root = try temporaryRoot()
        let library = FileLibrary(storageRoot: root)
        library.admit(accountA)
        let operation = SealedLibraryState()
        let finished = SealedLibraryState()
        let id = try XCTUnwrap(
          library.enqueueAccountTask(
            accountID: accountA,
            onFinished: {
              XCTAssertEqual(operation.calls, sealBeforeEntry ? 0 : 1)
              finished.calls += 1
            }, operation: { operation.calls += 1 }))
        XCTAssertEqual(finished.calls, 0)
        if sealBeforeEntry {
          library.accessController.lock()
          let drain = library.sealForAppLock()
          XCTAssertEqual(finished.calls, 0)
          await drain.wait()
          XCTAssertEqual(finished.calls, 1)
          await drain.wait()
        } else {
          await library.waitForAccountTask(id)
        }
        XCTAssertEqual(operation.calls, sealBeforeEntry ? 0 : 1)
        XCTAssertEqual(finished.calls, 1)
        await library.waitForAccountTask(id)
        XCTAssertEqual(finished.calls, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        XCTAssertTrue(library.transfers.isEmpty)
        XCTAssertTrue(library.offline.isEmpty)
      }
    }

    func testCancelActiveTransfersStopsOnlyReviewedWorkInTheCurrentAccount() async throws {
      let root = try temporaryRoot()
      let source = try sourceFile(root)
      let upload = SealedLibraryUpload()
      let download = SealedLibraryDownload(held: false)
      let library = FileLibrary(
        storageRoot: root, uploader: FileUploader(transport: upload, preflight: upload),
        downloader: FileDownloader(transport: download))
      cleanup(library, upload: upload, download: download)
      try library.restore(accounts: [account(accountA), account(accountB)])

      library.selectAccount(accountA)
      let admission = try library.accessController.captureAdmission()
      let uploadID = try XCTUnwrap(enqueue(library, source: source))
      library.selectAccount(accountB)
      library.cancelActiveTransfers(accountID: accountA, admission: admission, reviewed: [uploadID])
      await library.waitForAccountTask(uploadID)

      library.selectAccount(accountA)
      let nextUploadID = try XCTUnwrap(enqueue(library, source: source))
      let downloadID = try XCTUnwrap(
        library.download(
          item: item(), space: space(), account: account(accountA), request: try request()))
      let otherID = try XCTUnwrap(
        library.upload(
          source: source, name: "other.txt",
          destination: space().davRoot.appendingPathComponent("other.txt"),
          space: space(), account: account(accountB), credential: { .bearer("synthetic") }))
      let localWork = SealedLibraryState()
      let localID = try XCTUnwrap(
        library.enqueueAccountTask(accountID: accountA) { localWork.calls += 1 })

      let reviewed = Set([uploadID, nextUploadID, downloadID, otherID, localID])
      let laterID = try XCTUnwrap(enqueue(library, source: source, name: "later.txt"))
      library.cancelActiveTransfers(accountID: accountA, admission: admission, reviewed: reviewed)
      for id in [nextUploadID, downloadID, otherID, localID, laterID] {
        await library.waitForAccountTask(id)
      }

      let history = Dictionary(uniqueKeysWithValues: library.transfers.map { ($0.id, $0.status) })
      XCTAssertEqual(history[uploadID], .completed)
      XCTAssertEqual(history[nextUploadID], .cancelled)
      XCTAssertEqual(history[downloadID], .cancelled)
      XCTAssertEqual(history[otherID], .completed)
      XCTAssertEqual(history[laterID], .completed)
      XCTAssertTrue(library.isAccountAdmitted(accountA))
      XCTAssertEqual(localWork.calls, 1)
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    }

    func testClearHistoryKeepsActiveTransfersAndCompletionsOutsideTheReview() async throws {
      let root = try temporaryRoot()
      let source = try sourceFile(root)
      let upload = SealedLibraryUpload()
      let download = SealedLibraryDownload()
      let library = FileLibrary(
        storageRoot: root, uploader: FileUploader(transport: upload, preflight: upload),
        downloader: FileDownloader(transport: download))
      cleanup(library, upload: upload, download: download)
      let historyURL = root.appendingPathComponent("transfers.json")
      let completed = TransferEntry(
        id: UUID().uuidString, accountID: accountA, item: item(), space: space(),
        startedAt: Date(), status: .completed, received: 4)
      let otherAccount = TransferEntry(
        id: UUID().uuidString, accountID: accountB, item: item(), space: space(),
        startedAt: Date(), status: .completed, received: 4)
      let interruptedUpload = TransferEntry(
        id: UUID().uuidString, accountID: accountA, item: item(), space: space(),
        startedAt: Date(), status: .interrupted, received: 0, direction: .upload)
      try JSONEncoder().encode([completed, otherAccount, interruptedUpload]).write(to: historyURL)
      try library.restore(accounts: [account(accountA), account(accountB)])
      library.selectAccount(accountA)
      let admission = try library.accessController.captureAdmission()
      let credential = SealedLibraryState()
      defer { credential.release() }
      let activeUpload = try XCTUnwrap(
        enqueue(library, source: source, credential: { await credential.token() }))
      let activeDownload = try XCTUnwrap(
        library.download(
          item: item(), space: space(), account: account(accountA), request: try request()))
      try await wait { credential.entered }
      try await wait { await download.entered }

      // This upload is preparing at review time and finishes before confirmation.
      let finishesAfterReview = try XCTUnwrap(
        enqueue(library, source: source, name: "finishes-after-review.txt"))
      let clear = try XCTUnwrap(
        library.captureHistoryClear(accountID: accountA, admission: admission))
      XCTAssertEqual(clear.count, 1)
      let arrivesAfterReview = try XCTUnwrap(
        enqueue(library, source: source, name: "arrives-after-review.txt"))
      await library.waitForAccountTask(finishesAfterReview)
      await library.waitForAccountTask(arrivesAfterReview)

      let clearance = SealedLibraryState()
      let clearing = Task {
        await library.clearHistory(clear) { true }
        clearance.finished = true
      }
      defer { clearing.cancel() }
      try await wait { clearance.finished }
      await clearing.value

      func status(_ id: String) -> TransferEntry.Status? {
        library.transfers.first(where: { $0.id == id })?.status
      }
      XCTAssertNil(status(completed.id))
      XCTAssertEqual(status(otherAccount.id), .completed)
      XCTAssertEqual(status(interruptedUpload.id), .interrupted)
      XCTAssertEqual(status(activeUpload), .preparing)
      XCTAssertEqual(status(activeDownload), .downloading)
      XCTAssertEqual(status(finishesAfterReview), .completed)
      XCTAssertEqual(status(arrivesAfterReview), .completed)
      XCTAssertTrue(library.offline.isEmpty)

      credential.release()
      await download.release()
      await library.waitForAccountTask(activeUpload)
      await library.waitForAccountTask(activeDownload)
      XCTAssertEqual(status(activeUpload), .completed)
      XCTAssertEqual(status(activeDownload), .completed)
      XCTAssertEqual(library.offline.count, 1)

      let retry = try XCTUnwrap(
        library.captureHistoryClear(accountID: accountA, admission: admission))
      XCTAssertEqual(retry.count, 4)
      let moved = root.appendingPathComponent("saved-transfers.json")
      try FileManager.default.moveItem(at: historyURL, to: moved)
      try FileManager.default.createDirectory(at: historyURL, withIntermediateDirectories: false)
      await library.clearHistory(retry) { true }
      XCTAssertEqual(status(arrivesAfterReview), .completed)
      XCTAssertNotNil(library.message)
      try FileManager.default.removeItem(at: historyURL)
      try FileManager.default.moveItem(at: moved, to: historyURL)

      await library.clearHistory(retry) { false }
      XCTAssertEqual(status(arrivesAfterReview), .completed)
      await library.clearHistory(retry) { true }
      let persisted = try JSONDecoder().decode(
        [TransferEntry].self, from: Data(contentsOf: historyURL))
      XCTAssertEqual(Set(persisted.map(\.id)), Set([otherAccount.id, interruptedUpload.id]))
      XCTAssertEqual(library.offline.count, 1)
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    }

    func testInitialLocalCleanupCannotOverwriteUnreadSavedHistory() throws {
      let root = try temporaryRoot()
      let entry = TransferEntry(
        id: UUID().uuidString, accountID: accountA, item: item(), space: space(),
        startedAt: Date(), status: .completed, received: 4)
      let saved = try JSONEncoder().encode([entry])
      let file = root.appendingPathComponent("transfers.json")
      try saved.write(to: file)
      let library = FileLibrary(storageRoot: root)
      library.accessController.lock()
      _ = library.sealForAppLock()
      let preparation = try library.accessController.beginHostedPreparation()
      XCTAssertFalse(
        try library.retryLocalCleanupForAppLock(accountID: accountA, preparation: preparation) {
          throw FixtureError.cleanup
        })
      XCTAssertEqual(try Data(contentsOf: file), saved)
      XCTAssertTrue(
        try library.retryLocalCleanupForAppLock(
          accountID: accountA, preparation: preparation, sourceCleanup: {}))
      XCTAssertEqual(try Data(contentsOf: file), saved)
      try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation)
      let admission = try library.accessController.commitHostedPreparation(preparation)
      try library.publishForAppLock(admission: admission)
      XCTAssertEqual(library.transfers.map(\.id), [entry.id])
      XCTAssertEqual(library.transfers.first?.status, .completed)
    }

    func testSealRevokesBothAccountsAndDirectFileAccessBeforeJoiningEitherTask() async throws {
      let root = try temporaryRoot()
      let record = OfflineRecord(accountID: accountA, item: item(), spaceID: space().id)
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline"))
      let pending = try catalog.stagingURL(for: record)
      try Data("data".utf8).write(to: pending)
      let saved = try catalog.commit(record, downloadedFile: pending)
      let completed = TransferEntry(
        id: UUID().uuidString, accountID: accountA, item: item(), space: space(),
        startedAt: Date(), status: .completed, received: 4)
      try JSONEncoder().encode([completed]).write(to: root.appendingPathComponent("transfers.json"))
      let backend = SealedLibraryUpload()
      let downloader = SealedLibraryDownload(held: false)
      let library = FileLibrary(
        storageRoot: root, uploader: FileUploader(transport: backend, preflight: backend),
        downloader: FileDownloader(transport: downloader))
      cleanup(library, upload: backend, download: downloader)
      try library.restore(accounts: [account(accountA), account(accountB)])
      library.selectAccount(accountA)
      XCTAssertEqual(library.offline, [record])
      XCTAssertEqual(library.transfers.map(\.id), [completed.id])
      let first = SealedLibraryState()
      let second = SealedLibraryState()
      defer {
        first.release()
        second.release()
      }
      XCTAssertNotNil(library.enqueueAccountTask(accountID: accountA) { await first.hold() })
      XCTAssertNotNil(library.enqueueAccountTask(accountID: accountB) { await second.hold() })
      try await wait { first.entered && second.entered }
      let oldAdmission = try library.accessController.captureAdmission()
      library.message = "Synthetic visible notice"
      library.accessController.lock()
      let drain = library.sealForAppLock()
      XCTAssertFalse(library.isAccountAdmitted(accountA))
      XCTAssertFalse(library.isAccountAdmitted(accountB))
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertTrue(library.offline.isEmpty)
      XCTAssertTrue(library.uploadProgress.isEmpty)
      XCTAssertTrue(library.pendingLocalRecoveryAccounts.isEmpty)
      XCTAssertNil(library.message)
      library.message = "Late synthetic notice"
      XCTAssertNil(library.message)
      library.admit(accountA)
      library.selectAccount(accountA)
      XCTAssertThrowsError(try library.restore(accounts: [account(accountA)]))
      XCTAssertThrowsError(try library.previewURL(record))
      library.removeOffline(record)
      XCTAssertEqual(try Data(contentsOf: saved), Data("data".utf8))
      XCTAssertNil(library.enqueueAccountTask(accountID: accountA) { first.calls += 1 })
      XCTAssertFalse(library.retryLocalCleanup(accountID: accountA) { first.calls += 1 })
      XCTAssertNil(
        enqueue(
          library, source: saved,
          credential: {
            first.calls += 1
            return .bearer("synthetic")
          }, sourceFinished: { first.calls += 1 }))
      library.download(
        item: item(), space: space(), account: account(accountA), request: try request())
      XCTAssertEqual(first.calls, 0)
      let downloadStarted = await downloader.entered
      let methods = await backend.methods
      XCTAssertFalse(downloadStarted)
      XCTAssertTrue(methods.isEmpty)
      let preparation = try library.accessController.beginHostedPreparation()
      XCTAssertThrowsError(
        try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation))
      XCTAssertThrowsError(
        try library.retryLocalCleanupForAppLock(accountID: accountA, preparation: preparation) {
          first.calls += 1
        })
      let joined = SealedLibraryState()
      let waiter = Task {
        await drain.wait()
        joined.finished = true
      }
      first.release()
      await Task.yield()
      XCTAssertFalse(joined.finished)
      second.release()
      await waiter.value
      XCTAssertTrue(joined.finished)
      try library.prepareForAppLock(
        accounts: [account(accountA), account(accountB)], preparation: preparation)
      XCTAssertTrue(library.transfers.isEmpty)
      let admission = try library.accessController.commitHostedPreparation(preparation)
      try library.publishForAppLock(admission: admission)
      XCTAssertFalse(library.accessController.accepts(oldAdmission))
      XCTAssertEqual(library.transfers.map(\.id), [completed.id])
      library.selectAccount(accountA)
      XCTAssertEqual(try library.previewURL(record), saved)
      XCTAssertEqual(first.calls, 0)
    }

    func testHeldCredentialCannotSubmitAfterSealAndSameAccountReadmission() async throws {
      let root = try temporaryRoot()
      let source = try sourceFile(root)
      let backend = SealedLibraryUpload()
      let library = FileLibrary(
        storageRoot: root, uploader: FileUploader(transport: backend, preflight: backend))
      cleanup(library, upload: backend)
      try library.restore(accounts: [account(accountA)])
      let credential = SealedLibraryState()
      defer { credential.release() }
      let sourceOwner = SealedLibraryState()
      let id = try XCTUnwrap(
        enqueue(
          library, source: source, credential: { await credential.token() },
          sourceFinished: { sourceOwner.calls += 1 }))
      try await wait { credential.entered }
      XCTAssertEqual(sourceOwner.calls, 1)
      library.accessController.lock()
      let drain = library.sealForAppLock()
      let joined = SealedLibraryState()
      let waiter = Task {
        await drain.wait()
        joined.finished = true
      }
      await Task.yield()
      XCTAssertFalse(joined.finished)
      credential.release()
      await waiter.value
      XCTAssertEqual(sourceOwner.calls, 1)
      XCTAssertTrue(library.transfers.isEmpty)
      let methods = await backend.methods
      XCTAssertTrue(methods.isEmpty)
      try readmit(library)
      XCTAssertEqual(library.transfers.first(where: { $0.id == id })?.status, .cancelled)
      let fresh = try XCTUnwrap(enqueue(library, source: source))
      await library.waitForAccountTask(fresh)
      XCTAssertEqual(library.transfers.first(where: { $0.id == fresh })?.status, .completed)
      let freshMethods = await backend.methods
      XCTAssertEqual(freshMethods, ["HEAD", "PUT"])
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    }

    func testAcknowledgementAndFailedHistorySourceReceiptsSurviveHiddenProjection() async throws {
      let root = try temporaryRoot()
      let source = try sourceFile(root)
      let history = root.appendingPathComponent("transfers.json")
      let backend = SealedLibraryUpload(beforeAcknowledgement: {
        try FileManager.default.removeItem(at: history)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
      })
      let library = FileLibrary(
        storageRoot: root, uploader: FileUploader(transport: backend, preflight: backend))
      cleanup(library, upload: backend)
      try library.restore(accounts: [account(accountA)])
      let sourceOwner = SealedLibraryState()
      let id = try XCTUnwrap(
        enqueue(
          library, source: source,
          sourceFinished: {
            sourceOwner.calls += 1
            throw FixtureError.cleanup
          }))
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(accountA))
      library.accessController.lock()
      let drain = library.sealForAppLock()
      await drain.wait()
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertTrue(library.pendingLocalRecoveryAccounts.isEmpty)
      XCTAssertNil(library.message)
      let recovery = SealedLibraryState()
      XCTAssertFalse(library.retryLocalCleanup(accountID: accountA) { recovery.calls += 1 })
      XCTAssertEqual(recovery.calls, 0)
      let preparation = try library.accessController.beginHostedPreparation()
      XCTAssertThrowsError(
        try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation))
      XCTAssertFalse(
        try library.retryLocalCleanupForAppLock(accountID: accountA, preparation: preparation) {
          throw FixtureError.cleanup
        })
      try FileManager.default.removeItem(at: history)
      XCTAssertTrue(
        try library.retryLocalCleanupForAppLock(accountID: accountA, preparation: preparation) {
          recovery.calls += 1
        })
      XCTAssertEqual(recovery.calls, 1)
      XCTAssertEqual(sourceOwner.calls, 1)
      XCTAssertTrue(library.transfers.isEmpty)
      try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation)
      let admission = try library.accessController.commitHostedPreparation(preparation)
      try library.publishForAppLock(admission: admission)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertTrue(library.pendingLocalRecoveryAccounts.isEmpty)
      let persisted = try JSONDecoder().decode(
        [TransferEntry].self, from: Data(contentsOf: history))
      XCTAssertEqual(persisted.first?.status, .completed)
      let methods = await backend.methods
      XCTAssertEqual(methods, ["HEAD", "PUT"])
      library.accessController.lock()
      _ = library.sealForAppLock()
      XCTAssertThrowsError(
        try library.retryLocalCleanupForAppLock(accountID: accountA, preparation: preparation) {
          recovery.calls += 1
        })
      XCTAssertEqual(recovery.calls, 1)
    }

    func testSubmittedCancellationKeepsUncertainOutcomeAndRejectsOldProgressAfterReadmission()
      async throws
    {
      let root = try temporaryRoot()
      let source = try sourceFile(root)
      let backend = SealedLibraryUpload(held: true)
      let library = FileLibrary(
        storageRoot: root, uploader: FileUploader(transport: backend, preflight: backend))
      cleanup(library, upload: backend)
      try library.restore(accounts: [account(accountA)])
      let id = try XCTUnwrap(enqueue(library, source: source))
      try await wait { await backend.entered }
      await backend.emit(1)
      XCTAssertEqual(library.uploadProgress[id]?.sent, 1)
      library.accessController.lock()
      let drain = library.sealForAppLock()
      await backend.emit(4)
      XCTAssertTrue(library.uploadProgress.isEmpty)
      await backend.release()
      await drain.wait()
      XCTAssertTrue(library.transfers.isEmpty)
      try readmit(library)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      await backend.emit(3)
      XCTAssertTrue(library.uploadProgress.isEmpty)
      let methods = await backend.methods
      XCTAssertEqual(methods, ["HEAD", "PUT"])
      XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    }

    func testCancelledDownloadCannotCommitAndFreshDownloadCanAfterReadmission() async throws {
      let root = try temporaryRoot()
      let backend = SealedLibraryDownload()
      let library = FileLibrary(storageRoot: root, downloader: FileDownloader(transport: backend))
      cleanup(library, download: backend)
      try library.restore(accounts: [account(accountA)])
      library.selectAccount(accountA)
      library.download(
        item: item(), space: space(), account: account(accountA), request: try request())
      try await wait { await backend.entered }
      library.accessController.lock()
      let drain = library.sealForAppLock()
      await backend.release()
      await drain.wait()
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline"))
      XCTAssertTrue(try catalog.read(accountID: accountA).isEmpty)
      XCTAssertTrue(library.offline.isEmpty)
      try readmit(library)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      library.selectAccount(accountA)
      XCTAssertTrue(library.offline.isEmpty)
      library.download(
        item: item(), space: space(), account: account(accountA), request: try request())
      let id = try XCTUnwrap(library.transfers.first?.id)
      await library.waitForAccountTask(id)
      XCTAssertEqual(library.transfers.first?.status, .completed)
      XCTAssertEqual(library.offline.count, 1)
      let saved = try library.previewURL(try XCTUnwrap(library.offline.first))
      XCTAssertEqual(try Data(contentsOf: saved), Data("data".utf8))
    }

    func testFailedDownloadCleanupRemainsRecoveryDebtWhileHiddenUntilRealLocalRetry() async throws {
      let root = try temporaryRoot()
      let backend = SealedLibraryDownload()
      let library = FileLibrary(storageRoot: root, downloader: FileDownloader(transport: backend))
      cleanup(library, download: backend)
      try library.restore(accounts: [account(accountA)])
      library.download(
        item: item(), space: space(), account: account(accountA), request: try request())
      try await wait { await backend.entered }
      let pending = root.appendingPathComponent("Offline/\(accountA.lowercased())/pending")
      let names = try FileManager.default.contentsOfDirectory(atPath: pending.path)
      let partialName = try XCTUnwrap(names.first(where: { $0.hasSuffix(".partial") }))
      let partial = pending.appendingPathComponent(partialName)
      var information = stat()
      XCTAssertEqual(Darwin.lstat(partial.path, &information), 0)
      let originalFlags = information.st_flags
      guard Darwin.chflags(partial.path, originalFlags | UInt32(UF_IMMUTABLE)) == 0 else {
        XCTFail("Owned download fixture could not establish real unlink denial.")
        await backend.release()
        await library.waitForAccountTask(try XCTUnwrap(library.transfers.first?.id))
        return
      }
      defer { _ = Darwin.chflags(partial.path, originalFlags) }
      library.accessController.lock()
      let drain = library.sealForAppLock()
      await backend.release()
      await drain.wait()
      XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
      XCTAssertTrue(library.pendingLocalRecoveryAccounts.isEmpty)
      XCTAssertNil(library.message)
      let preparation = try library.accessController.beginHostedPreparation()
      XCTAssertThrowsError(
        try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation))
      XCTAssertFalse(
        try library.retryLocalCleanupForAppLock(
          accountID: accountA, preparation: preparation, sourceCleanup: {}))
      XCTAssertEqual(Darwin.chflags(partial.path, originalFlags), 0)
      XCTAssertTrue(
        try library.retryLocalCleanupForAppLock(
          accountID: accountA, preparation: preparation, sourceCleanup: {}))
      XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
      try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation)
      let admission = try library.accessController.commitHostedPreparation(preparation)
      try library.publishForAppLock(admission: admission)
      XCTAssertTrue(library.pendingLocalRecoveryAccounts.isEmpty)
      XCTAssertEqual(library.transfers.first?.status, .cancelled)
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline"))
      XCTAssertTrue(try catalog.read(accountID: accountA).isEmpty)
    }

    private func cleanup(
      _ library: FileLibrary, upload: SealedLibraryUpload? = nil,
      download: SealedLibraryDownload? = nil
    ) {
      let accounts = [accountA, accountB]
      addTeardownBlock {
        await upload?.release()
        await download?.release()
        for accountID in accounts { await library.cancelAll(accountID: accountID) }
      }
    }

    private func readmit(_ library: FileLibrary) throws {
      let preparation = try library.accessController.beginHostedPreparation()
      try library.prepareForAppLock(accounts: [account(accountA)], preparation: preparation)
      let admission = try library.accessController.commitHostedPreparation(preparation)
      try library.publishForAppLock(admission: admission)
    }

    private func enqueue(
      _ library: FileLibrary, source: URL, name: String = "uploaded.txt",
      credential: @escaping @MainActor () async throws -> AccessCredential = {
        .bearer("synthetic")
      },
      sourceFinished: @escaping @MainActor () throws -> Void = {}
    ) -> String? {
      library.upload(
        source: source, name: name,
        destination: space().davRoot.appendingPathComponent(name),
        space: space(), account: account(accountA), credential: credential,
        sourceFinished: sourceFinished)
    }

    private func account(_ id: String) -> SavedAccount {
      SavedAccount(
        id: id, server: URL(string: "https://cloud.example.test")!,
        username: "synthetic", displayName: "Synthetic")
    }
    private func space() -> CloudSpace {
      CloudSpace(
        id: "personal", name: "Personal",
        davRoot: URL(string: "https://cloud.example.test/dav/spaces/personal/")!, rootItemID: "root"
      )
    }
    private func item() -> CloudItem {
      CloudItem(
        id: "file", name: "synthetic.txt",
        url: space().davRoot.appendingPathComponent("synthetic.txt"),
        isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    }
    private func request() throws -> URLRequest {
      let client = OpenCloudClient(
        account: CloudAccount(
          id: accountA, server: account(accountA).server, displayName: "Synthetic"))
      return try client.downloadRequest(for: item(), in: space(), credential: .bearer("synthetic"))
    }
    private func temporaryRoot() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      return root
    }
    private func sourceFile(_ root: URL) throws -> URL {
      let source = root.appendingPathComponent("source.txt")
      try Data("data".utf8).write(to: source)
      return source
    }
    private func wait(_ condition: @MainActor () async -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(10)
      while !(await condition()) {
        guard ContinuousClock.now < deadline else {
          XCTFail("Synthetic operation did not reach its gate.")
          throw FixtureError.timeout
        }
        try await Task.sleep(for: .milliseconds(10))
      }
    }
  }
#endif
