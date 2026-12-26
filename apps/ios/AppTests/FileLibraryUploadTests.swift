import Foundation
import RaiunCore
import XCTest

@testable import Raiun

private actor LibraryUploadBackend: FileUploadTransport, HTTPTransport {
  private var requests: [URLRequest] = []
  private var source: URL?
  private var bytes: Data?
  private let held: Bool
  private let headStatus: @Sendable (URLRequest) async -> Int
  private let putStatus: @Sendable (URLRequest) -> Int
  private let beforeAcknowledgement: @Sendable () throws -> Void
  private var releaseContinuation: CheckedContinuation<Void, Never>?

  init(
    held: Bool = false, headStatus: @escaping @Sendable (URLRequest) async -> Int = { _ in 404 },
    putStatus: @escaping @Sendable (URLRequest) -> Int = { _ in 201 },
    beforeAcknowledgement: @escaping @Sendable () throws -> Void = {}
  ) {
    self.held = held
    self.headStatus = headStatus
    self.putStatus = putStatus
    self.beforeAcknowledgement = beforeAcknowledgement
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    return HTTPResponse(status: await headStatus(request), body: Data(), url: request.url)
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    async throws -> FileUploadResponse
  {
    requests.append(request)
    self.source = source
    bytes = try Data(contentsOf: source)
    if held { await withCheckedContinuation { releaseContinuation = $0 } }
    try beforeAcknowledgement()
    return FileUploadResponse(
      url: try XCTUnwrap(request.url), status: putStatus(request), receivedBytes: 0)
  }

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    try await start?()
    return try await upload(request, from: source, maximumResponseBytes: maximumResponseBytes)
  }

  func reachedUpload() -> Bool { source != nil }
  func snapshot() -> ([URLRequest], URL?, Data?) { (requests, source, bytes) }
  func release() {
    releaseContinuation?.resume()
    releaseContinuation = nil
  }
}

private actor SecondScanHeadGate {
  private var continuation: CheckedContinuation<Void, Never>?
  private var released = false

  func wait() async {
    if !released { await withCheckedContinuation { continuation = $0 } }
  }

  func entered() -> Bool { continuation != nil }

  func release() {
    released = true
    continuation?.resume()
    continuation = nil
  }
}

@MainActor
private final class LibraryCredentialGate {
  private(set) var entered = false
  private(set) var cancellationObserved = false
  private var released = false
  private var continuation: CheckedContinuation<AccessCredential, Never>?

  func token() async -> AccessCredential {
    entered = true
    return await withTaskCancellationHandler {
      if released { return .bearer("synthetic-token") }
      return await withCheckedContinuation { continuation = $0 }
    } onCancel: {
      Task { @MainActor in self.cancellationObserved = true }
    }
  }

  func release() {
    released = true
    continuation?.resume(returning: .bearer("synthetic-token"))
    continuation = nil
  }
}

@MainActor
final class FileLibraryUploadTests: XCTestCase {
  private enum FixtureError: Error { case cleanup, timeout }
  private let accountID = "11111111-1111-4111-8111-111111111111"

  func testQueuePersistsBeforeStartAndCompletedUploadPreservesOriginalAndConditions() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let backend = LibraryUploadBackend(held: true)
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    var credentialCalls = 0
    var sourceCalls = 0
    let id = try XCTUnwrap(
      enqueue(
        library, source: source,
        credential: {
          credentialCalls += 1
          return .bearer("synthetic-token")
        }, sourceFinished: { sourceCalls += 1 }))
    let queued = try readHistory(root)
    XCTAssertEqual(queued.first?.id, id)
    XCTAssertEqual(queued.first?.status, .preparing)
    XCTAssertEqual(queued.first?.transferDirection, .upload)
    XCTAssertEqual(credentialCalls, 0)
    XCTAssertEqual(sourceCalls, 0)

    try await waitUntil { await backend.reachedUpload() }
    XCTAssertEqual(sourceCalls, 1)
    XCTAssertEqual(credentialCalls, 1)
    XCTAssertEqual(library.transfers.first?.status, .uploading)
    XCTAssertEqual(library.transfers.first?.received, 4)
    XCTAssertEqual(library.transfers.first?.totalBytes, 4)
    let (requests, privateSource, bytes) = await backend.snapshot()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT"])
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(requests.last?.value(forHTTPHeaderField: "If-Match"))
    XCTAssertNotEqual(privateSource, source)
    XCTAssertEqual(bytes, Data("data".utf8))
    XCTAssertFalse(
      String(
        decoding: try Data(contentsOf: root.appendingPathComponent("transfers.json")),
        as: UTF8.self
      ).contains("synthetic-token"))

    await backend.release()
    try await waitUntil { library.transfers.first?.status == .completed }
    XCTAssertEqual(try readHistory(root).first?.status, .completed)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    XCTAssertEqual(sourceCalls, 1)
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  func testOccupiedDestinationDoesNotSubmitPutOrReportAnUncertainUpload() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let backend = LibraryUploadBackend(headStatus: { _ in 200 })
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    let id = try XCTUnwrap(enqueue(library, source: source))
    try await waitUntil { library.transfers.first?.status == .failed }

    let (requests, privateSource, _) = await backend.snapshot()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD"])
    XCTAssertNil(privateSource)
    XCTAssertEqual(library.transfers.first?.id, id)
    XCTAssertEqual(try readHistory(root).first?.uploadFailure, .occupiedDestination)
    XCTAssertEqual(
      library.message, String(localized: "A file with this name already exists in the destination.")
    )
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  func testChangedReviewedPickerSourceNeverGetsCredentialsOrSendsARequest() async throws {
    for rejectedCheck in [1, 2] {
      let root = try temporaryRoot()
      let source = try sourceFile(root)
      let backend = LibraryUploadBackend()
      let library = makeLibrary(root, backend: backend)
      library.admit(accountID)
      var validations = 0
      var released = false
      let name = "report (1).txt"
      let id = try XCTUnwrap(
        library.upload(
          source: source, name: name, destination: space().davRoot.appendingPathComponent(name),
          space: space(), account: account(),
          credential: {
            XCTFail("A changed source reached credential acquisition")
            return .bearer("synthetic-token")
          },
          validatePickerSource: {
            validations += 1
            if validations == rejectedCheck { throw UploadPickerError.changedCopy }
          },
          sourceFinished: { released = true }))

      await library.waitForAccountTask(id)
      let (requests, _, _) = await backend.snapshot()
      XCTAssertEqual(validations, rejectedCheck)
      XCTAssertTrue(released)
      XCTAssertTrue(requests.isEmpty)
      XCTAssertEqual(try readHistory(root).first?.status, .failed)
      XCTAssertTrue(try stagedNames(root).isEmpty)
    }
  }

  func testCancelUploadConflictsKeepsOtherAccountsLaterConflictsAndUncertainUploads() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let other = SavedAccount(
      id: "22222222-2222-4222-8222-222222222222", server: account().server,
      username: "other-synthetic", displayName: "Other Synthetic")
    let legacyUpload = entry(.cancelled, direction: .upload)
    let interruptedUpload = entry(.interrupted, direction: .upload)
    try JSONEncoder().encode([legacyUpload, interruptedUpload])
      .write(to: root.appendingPathComponent("transfers.json"))
    let available = Set(["uncertain.txt", "active-during-clear.txt", "later-success.txt"])
    let backend = LibraryUploadBackend(
      headStatus: { available.contains($0.url?.lastPathComponent ?? "") ? 404 : 200 },
      putStatus: { $0.url?.lastPathComponent == "uncertain.txt" ? 500 : 201 })
    let library = makeLibrary(root, backend: backend)
    try library.restore(accounts: [account(), other])
    library.selectAccount(accountID)
    let admission = try library.accessController.captureAdmission()
    let conflict = try XCTUnwrap(enqueue(library, source: source))
    let uncertain = try XCTUnwrap(enqueue(library, source: source, name: "uncertain.txt"))
    let otherConflict = try XCTUnwrap(enqueue(library, source: source, owner: other))
    for id in [conflict, uncertain, otherConflict] { await library.waitForAccountTask(id) }
    let request = try XCTUnwrap(
      library.captureUploadConflictCancellation(accountID: accountID, admission: admission))
    let laterConflict = try XCTUnwrap(enqueue(library, source: source, name: "later.txt"))
    await library.waitForAccountTask(laterConflict)
    let active = try XCTUnwrap(enqueue(library, source: source, name: "active.txt"))
    let activeStatus = { library.transfers.first(where: { $0.id == active })?.status }
    XCTAssertEqual(activeStatus(), .preparing)
    XCTAssertNil(library.captureHistoryClear(accountID: accountID, admission: admission))

    library.cancelUploadConflicts(request)

    XCTAssertEqual(activeStatus(), .preparing)
    await library.waitForAccountTask(active)
    let history = Dictionary(uniqueKeysWithValues: try readHistory(root).map { ($0.id, $0) })
    XCTAssertEqual(history[conflict]?.status, .cancelled)
    XCTAssertEqual(history[conflict]?.uploadFailure, .occupiedDestination)
    for id in [uncertain, otherConflict, laterConflict, active] {
      XCTAssertEqual(history[id]?.status, .failed)
    }
    XCTAssertNil(history[uncertain]?.uploadFailure)
    XCTAssertEqual(history[legacyUpload.id]?.status, .cancelled)
    XCTAssertEqual(history[interruptedUpload.id]?.status, .interrupted)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    XCTAssertTrue(try stagedNames(root).isEmpty)
    let (requests, _, _) = await backend.snapshot()
    XCTAssertEqual(
      requests.filter { $0.httpMethod == "PUT" }.compactMap { $0.url?.lastPathComponent },
      ["uncertain.txt"])

    let credential = LibraryCredentialGate()
    defer { credential.release() }
    let activeDuringClear = try XCTUnwrap(
      enqueue(
        library, source: source, name: "active-during-clear.txt",
        credential: { await credential.token() }))
    try await waitUntil { credential.entered }
    let clear = try XCTUnwrap(
      library.captureHistoryClear(accountID: accountID, admission: admission))
    XCTAssertEqual(clear.count, 1)
    let laterSuccess = try XCTUnwrap(enqueue(library, source: source, name: "later-success.txt"))
    await library.waitForAccountTask(laterSuccess)

    var clearFinished = false
    let clearing = Task {
      await library.clearHistory(clear) { true }
      clearFinished = true
    }
    defer { clearing.cancel() }
    try await waitUntil { clearFinished }
    await clearing.value

    let remaining = Dictionary(
      uniqueKeysWithValues: try readHistory(root).map { ($0.id, $0.status) })
    XCTAssertEqual(
      Set(remaining.keys),
      Set(history.keys).subtracting([conflict]).union([activeDuringClear, laterSuccess]))
    XCTAssertEqual(remaining[laterSuccess], .completed)
    XCTAssertEqual(remaining[activeDuringClear], .preparing)
    XCTAssertFalse(credential.cancellationObserved)
    credential.release()
    await library.waitForAccountTask(activeDuringClear)
    XCTAssertEqual(
      try readHistory(root).first(where: { $0.id == activeDuringClear })?.status, .completed)
  }

  func testCancelUploadConflictsRequiresCurrentAccountAndAppLockAdmission() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let library = makeLibrary(root, backend: LibraryUploadBackend(headStatus: { _ in 204 }))
    library.admit(accountID)
    library.selectAccount(accountID)
    let id = try XCTUnwrap(enqueue(library, source: source))
    await library.waitForAccountTask(id)
    let access = library.accessController
    let admission = try access.captureAdmission()
    let request = try XCTUnwrap(
      library.captureUploadConflictCancellation(accountID: accountID, admission: admission))
    library.selectAccount(nil)
    library.cancelUploadConflicts(request)
    XCTAssertEqual(try readHistory(root).first?.status, .failed)

    access.lock()
    let preparation = try access.beginHostedPreparation()
    let newAdmission = try access.commitHostedPreparation(preparation)
    library.selectAccount(accountID)
    library.cancelUploadConflicts(request)
    XCTAssertEqual(try readHistory(root).first?.status, .failed)
    let current = try XCTUnwrap(
      library.captureUploadConflictCancellation(accountID: accountID, admission: newAdmission))
    library.cancelUploadConflicts(current)
    XCTAssertEqual(try readHistory(root).first?.status, .cancelled)
  }

  func testCancelUploadConflictsWaitsForRecoveryAndPublishesOnlyAfterPersistence() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let historyURL = root.appendingPathComponent("transfers.json")
    let library = makeLibrary(root, backend: LibraryUploadBackend(headStatus: { _ in 200 }))
    library.admit(accountID)
    library.selectAccount(accountID)
    let first = try XCTUnwrap(enqueue(library, source: source))
    await library.waitForAccountTask(first)
    let admission = try library.accessController.captureAdmission()
    let request = try XCTUnwrap(
      library.captureUploadConflictCancellation(accountID: accountID, admission: admission))
    let cleanupPending = try XCTUnwrap(
      enqueue(library, source: source, sourceFinished: { throw FixtureError.cleanup }))
    await library.waitForAccountTask(cleanupPending)
    XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(accountID))
    XCTAssertNil(
      library.captureUploadConflictCancellation(accountID: accountID, admission: admission))
    library.cancelUploadConflicts(request)
    XCTAssertEqual(try readHistory(root).map(\.status), [.failed, .failed])
    XCTAssertTrue(library.retryLocalCleanup(accountID: accountID))

    let priorHistory = root.appendingPathComponent("saved-transfers.json")
    try FileManager.default.moveItem(at: historyURL, to: priorHistory)
    try FileManager.default.createDirectory(at: historyURL, withIntermediateDirectories: false)
    library.cancelUploadConflicts(request)
    XCTAssertEqual(library.transfers.map(\.status), [.failed, .failed])
    XCTAssertEqual(
      library.message,
      String(
        localized: "Upload conflicts could not be cancelled. Unlock your device and try again."))
    try FileManager.default.removeItem(at: historyURL)
    try FileManager.default.moveItem(at: priorHistory, to: historyURL)

    library.cancelUploadConflicts(request)
    let persisted = Dictionary(
      uniqueKeysWithValues: try readHistory(root).map { ($0.id, $0.status) })
    XCTAssertEqual(persisted[first], .cancelled)
    XCTAssertEqual(persisted[cleanupPending], .failed)
  }

  func testImmediateCancellationTracksPreparationBeforeFirstAwaitAndReleasesSourceOnce()
    async throws
  {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    var credentials = 0
    var sourceCalls = 0
    XCTAssertNotNil(
      enqueue(
        library, source: source,
        credential: {
          credentials += 1
          return .bearer("synthetic-token")
        }, sourceFinished: { sourceCalls += 1 }))

    await library.cancelAll(accountID: accountID)

    XCTAssertEqual(sourceCalls, 1)
    XCTAssertEqual(credentials, 0)
    XCTAssertEqual(library.transfers.first?.status, .cancelled)
    let snapshot = await backend.snapshot()
    XCTAssertTrue(snapshot.0.isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    try FileLibraryDisk.cleanupUploads(accountID: accountID, root: root)
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  func testGeneratedUploadKeepsCreateOnlyConditionsAndDiscardsProtectedCopy() async throws {
    let root = try temporaryRoot()
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    let content = Data("synthetic-generated-content".utf8)
    let destination = space().davRoot.appendingPathComponent("scan.pdf")
    func enqueue(limit: Int64) -> String? {
      library.upload(
        generated: content, maximumBytes: limit, contentType: "application/pdf",
        name: "scan.pdf", destination: destination, space: space(), account: account(),
        credential: { .bearer("synthetic-token") })
    }
    XCTAssertNil(enqueue(limit: Int64(content.count)))
    library.admit(accountID)
    XCTAssertNil(enqueue(limit: Int64(content.count) - 1))
    let id = try XCTUnwrap(enqueue(limit: Int64(content.count)))
    XCTAssertEqual(try readHistory(root).first?.status, .preparing)
    try await waitUntil {
      library.transfers.first(where: { $0.id == id })?.status == .completed
    }
    let (requests, source, bytes) = await backend.snapshot()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT"])
    XCTAssertEqual(requests.last?.url, destination)
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Content-Type"), "application/pdf")
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertEqual(bytes, content)
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(source).path))
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  func testGeneratedUploadChecksOwnerAgainAfterCreatePreflight() async throws {
    for permitted in [false, true] {
      let root = try temporaryRoot()
      let backend = LibraryUploadBackend()
      let library = makeLibrary(root, backend: backend)
      library.admit(accountID)
      let receipt = GeneratedUploadReceipt()
      let gateReached = expectation(description: "Authenticated PUT admission checked")
      let destination = space().davRoot.appendingPathComponent("note.ocnote")
      let identifier = try XCTUnwrap(
        library.upload(
          generated: Data("synthetic note".utf8), maximumBytes: 256,
          contentType: "application/octet-stream", name: "note.ocnote", destination: destination,
          space: space(), account: account(), receipt: receipt,
          beforeSubmit: {
            gateReached.fulfill()
            if !permitted { throw CancellationError() }
          },
          credential: { .bearer("synthetic-token") }))
      await library.waitForAccountTask(identifier)
      let gateResult = await XCTWaiter().fulfillment(of: [gateReached], timeout: 1)
      XCTAssertEqual(gateResult, .completed)
      let (requests, source, _) = await backend.snapshot()
      XCTAssertEqual(requests.map(\.httpMethod), permitted ? ["HEAD", "PUT"] : ["HEAD"])
      XCTAssertEqual(source != nil, permitted)
      XCTAssertEqual(receipt.result, permitted ? .uploaded : .notSent)
      XCTAssertEqual(try readHistory(root).first?.status, permitted ? .completed : .cancelled)
      XCTAssertTrue(try stagedNames(root).isEmpty)
    }
  }

  func testReviewedScanNamesAreBoundedAndValidateEveryDestination() throws {
    let client = OpenCloudClient(
      account: CloudAccount(id: accountID, server: account().server, displayName: "Synthetic"))
    let space = space()
    let targets = try ScanBatchTarget.review(baseName: " Scan ", count: 3) {
      try client.childURL(name: $0, parent: space.davRoot, in: space)
    }
    XCTAssertEqual(targets.map(\.name), ["Scan 01.jpg", "Scan 02.jpg", "Scan 03.jpg"])
    for base in [" ", "../scan", String(repeating: "描", count: 85)] {
      XCTAssertThrowsError(
        try ScanBatchTarget.review(baseName: base, count: 2) {
          try client.childURL(name: $0, parent: space.davRoot, in: space)
        })
    }
    XCTAssertThrowsError(
      try ScanBatchTarget.review(baseName: "Scan", count: 2) { _ in targets[0].url })
    XCTAssertThrowsError(
      try ScanBatchTarget.review(baseName: "Scan", count: 2) {
        try client.childURL(
          name: $0, parent: space.davRoot.appendingPathComponent("private.vault"), in: space)
      })
  }

  func testScanBatchStopsAfterOccupiedOrUncertainSecondPage() async throws {
    for occupied in [true, false] {
      let root = try temporaryRoot()
      let backend = LibraryUploadBackend(
        headStatus: { request in
          occupied && request.url?.lastPathComponent == "Scan 02.jpg" ? 200 : 404
        },
        putStatus: { request in request.url?.lastPathComponent == "Scan 02.jpg" ? 500 : 201 })
      let library = makeLibrary(root, backend: backend)
      library.admit(accountID)
      let space = space()
      let targets = try ScanBatchTarget.review(baseName: "Scan", count: 3) {
        space.davRoot.appendingPathComponent($0)
      }
      let batch = ScanBatchUpload(pages: [Data([1]), Data([2]), Data([3])], library: library)
      var outcomes: [ScanBatchUpload.Outcome] = []
      XCTAssertTrue(library.transfers.isEmpty)
      await batch.run(
        targets: targets,
        enqueue: { [lease = batch.lease] page, target, receipt in
          library.upload(
            generated: page, maximumBytes: 6, contentType: "image/jpeg", name: target.name,
            destination: target.url, space: space, account: self.account(),
            checkAdmission: { try lease.require() }, receipt: receipt,
            credential: { .bearer("synthetic-token") })
        }, didSettle: { outcomes = $0 })
      XCTAssertEqual(outcomes, [.uploaded, occupied ? .occupied : .unknown])
      XCTAssertTrue(batch.retryPages.isEmpty)
      let (requests, _, _) = await backend.snapshot()
      XCTAssertEqual(
        requests.compactMap { $0.url?.lastPathComponent },
        occupied
          ? ["Scan 01.jpg", "Scan 01.jpg", "Scan 02.jpg"]
          : ["Scan 01.jpg", "Scan 01.jpg", "Scan 02.jpg", "Scan 02.jpg"])
      XCTAssertTrue(
        requests.filter { $0.httpMethod == "PUT" }
          .allSatisfy { $0.value(forHTTPHeaderField: "If-None-Match") == "*" })
      let history = try readHistory(root)
      XCTAssertEqual(history.map(\.status), [.failed, .completed])
      XCTAssertEqual(history.first?.uploadFailure, occupied ? .occupiedDestination : nil)
      XCTAssertEqual(Set(library.transfers.map(\.id)).count, 2)
      XCTAssertTrue(try stagedNames(root).isEmpty)
    }
  }

  func testScanRetryKeepsOnlyUnsentSuffixAfterSecondPagePreflightFailure() async throws {
    let root = try temporaryRoot()
    let backend = LibraryUploadBackend(headStatus: {
      $0.url?.lastPathComponent == "Scan 02.jpg" ? 503 : 404
    })
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    let space = space()
    let targets = try ScanBatchTarget.review(baseName: "Scan", count: 3) {
      space.davRoot.appendingPathComponent($0)
    }
    let batch = ScanBatchUpload(pages: [Data([1]), Data([2]), Data([3])], library: library)
    var outcomes: [ScanBatchUpload.Outcome] = []
    await batch.run(
      targets: targets,
      enqueue: { [lease = batch.lease] page, target, receipt in
        library.upload(
          generated: page, maximumBytes: 6, contentType: "image/jpeg", name: target.name,
          destination: target.url, space: space, account: self.account(),
          checkAdmission: { try lease.require() }, receipt: receipt,
          credential: { .bearer("synthetic-token") })
      }, didSettle: { outcomes = $0 })
    XCTAssertEqual(outcomes, [.uploaded, .notSent])
    XCTAssertEqual(batch.retryPages, [Data([2]), Data([3])])
    let (requests, _, _) = await backend.snapshot()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT", "HEAD"])
    XCTAssertTrue(try stagedNames(root).isEmpty)
    batch.stop()
    XCTAssertTrue(batch.retryPages.isEmpty)
  }

  func testStoppingDuringSecondScanHEADWaitsForSettlementAndRefusesPUT() async throws {
    let root = try temporaryRoot()
    let gate = SecondScanHeadGate()
    let backend = LibraryUploadBackend(headStatus: { request in
      if request.url?.lastPathComponent == "Scan 02.jpg" { await gate.wait() }
      return 404
    })
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    let space = space()
    let targets = try ScanBatchTarget.review(baseName: "Scan", count: 3) {
      space.davRoot.appendingPathComponent($0)
    }
    let batch = ScanBatchUpload(pages: [Data([1]), Data([2]), Data([3])], library: library)
    let owner = account()
    var outcomes: [ScanBatchUpload.Outcome] = []
    var finished = false
    let work = Task {
      await batch.run(
        targets: targets,
        enqueue: { [lease = batch.lease] page, target, receipt in
          library.upload(
            generated: page, maximumBytes: 6, contentType: "image/jpeg", name: target.name,
            destination: target.url, space: space, account: owner,
            checkAdmission: { try lease.require() }, receipt: receipt,
            credential: { .bearer("synthetic-token") })
        }, didSettle: { outcomes = $0 })
      finished = true
    }
    do {
      try await waitUntil { await gate.entered() }
    } catch {
      batch.stop()
      await gate.release()
      await work.value
      throw error
    }
    batch.stop()
    XCTAssertEqual(outcomes, [.uploaded])
    XCTAssertFalse(finished)
    XCTAssertEqual(try stagedNames(root).count, 1)
    await gate.release()
    await work.value
    XCTAssertEqual(outcomes, [.uploaded, .notSent])
    let (requests, _, _) = await backend.snapshot()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT", "HEAD"])
    XCTAssertEqual(try readHistory(root).map(\.status), [.cancelled, .completed])
    XCTAssertTrue(batch.retryPages.isEmpty)
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  func testGeneratedReplacementOnlyAcknowledgesConfirmedPutIncludingEmptyText() async throws {
    for accepted in [true, false] {
      let root = try temporaryRoot()
      let backend = LibraryUploadBackend(beforeAcknowledgement: {
        if !accepted { throw CloudError.http(412) }
      })
      let library = makeLibrary(root, backend: backend)
      library.admit(accountID)
      var confirmed = 0
      let destination = space().davRoot.appendingPathComponent("notes.txt")
      let filter = try XCTUnwrap(
        library.upload(
          generated: Data(), maximumBytes: 262_144, contentType: "text/plain",
          name: "notes.txt", destination: destination, space: space(), account: account(),
          condition: .replace(expectedETag: "\"base-version\""),
          credential: { .bearer("synthetic-token") },
          acknowledged: { confirmed += 1 }))
      try await waitUntil {
        library.transfers.first(where: { $0.id == filter })?.status
          == (accepted ? .completed : .failed)
      }
      let (requests, _, bytes) = await backend.snapshot()
      XCTAssertEqual(requests.map(\.httpMethod), ["PUT"])
      XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "If-Match"), "\"base-version\"")
      XCTAssertNil(requests.first?.value(forHTTPHeaderField: "If-None-Match"))
      XCTAssertEqual(bytes, Data())
      XCTAssertEqual(confirmed, accepted ? 1 : 0)
      XCTAssertTrue(try stagedNames(root).isEmpty)
    }
  }

  func testRemovalAwaitsBlockedCredentialEvenAfterHistoryReconciliationAndRefusesLateToken()
    async throws
  {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    try library.restore(accounts: [account()])
    let gate = LibraryCredentialGate()
    var sourceCalls = 0
    XCTAssertNotNil(
      enqueue(
        library, source: source, credential: { await gate.token() },
        sourceFinished: { sourceCalls += 1 }))
    try await waitUntil { gate.entered }
    XCTAssertEqual(sourceCalls, 1)
    XCTAssertEqual(try stagedNames(root).count, 1)
    try library.restore(accounts: [])
    var removalStarted = false
    var removalFinished = false
    let removal = Task {
      removalStarted = true
      await library.cancelAll(accountID: accountID)
      removalFinished = true
    }
    try await waitUntil { removalStarted && gate.cancellationObserved }
    XCTAssertFalse(removalFinished)
    gate.release()
    await removal.value

    XCTAssertTrue(removalFinished)
    XCTAssertEqual(sourceCalls, 1)
    let snapshot = await backend.snapshot()
    XCTAssertTrue(snapshot.0.isEmpty)
    XCTAssertTrue(try stagedNames(root).isEmpty)
    XCTAssertTrue(library.transfers.isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    XCTAssertNil(enqueue(library, source: source))
  }

  func testNetworkCancellationMayHaveCommittedAndDoesNotRetryOrDeleteOriginal() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let backend = LibraryUploadBackend(held: true)
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    let id = try XCTUnwrap(enqueue(library, source: source))
    try await waitUntil { await backend.reachedUpload() }
    library.cancel(id)
    await backend.release()
    try await waitUntil { library.transfers.first?.status == .cancelled }
    XCTAssertTrue(library.message?.contains("Check the destination") == true)
    let snapshot = await backend.snapshot()
    XCTAssertEqual(snapshot.0.map(\.httpMethod), ["HEAD", "PUT"])
    XCTAssertTrue(try stagedNames(root).isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testImportFailureReleasesSourceOnceWithoutFetchingCredentials() async throws {
    let root = try temporaryRoot()
    let original = try sourceFile(root)
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    var credentials = 0
    var cleanupCalls = 0
    XCTAssertNotNil(
      enqueue(
        library, source: link,
        credential: {
          credentials += 1
          return .bearer("synthetic-token")
        }, sourceFinished: { cleanupCalls += 1 }))
    try await waitUntil { library.transfers.first?.status == .failed }
    XCTAssertEqual(credentials, 0)
    XCTAssertEqual(cleanupCalls, 1)
    let snapshot = await backend.snapshot()
    XCTAssertTrue(snapshot.0.isEmpty)
    XCTAssertEqual(try Data(contentsOf: original), Data("data".utf8))
  }

  func testCallbackFailureDoesNotTurnAcknowledgedUploadIntoFailure() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    var cleanupCalls = 0
    XCTAssertNotNil(
      enqueue(
        library, source: source,
        sourceFinished: {
          cleanupCalls += 1
          throw FixtureError.cleanup
        }))
    try await waitUntil { library.transfers.first?.status == .completed }
    XCTAssertEqual(cleanupCalls, 1)
    XCTAssertTrue(library.message?.hasPrefix("Upload complete.") == true)
    XCTAssertTrue(library.message?.contains("source copy") == true)
    XCTAssertEqual(try readHistory(root).first?.status, .completed)
    XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(accountID))
    XCTAssertFalse(
      library.retryLocalCleanup(accountID: accountID, sourceCleanup: { throw FixtureError.cleanup })
    )
    XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(accountID))
    var retried = false
    XCTAssertTrue(
      library.retryLocalCleanup(accountID: accountID, sourceCleanup: { retried = true }))
    XCTAssertTrue(retried)
    XCTAssertFalse(library.pendingLocalRecoveryAccounts.contains(accountID))
    XCTAssertEqual(cleanupCalls, 1)
    XCTAssertEqual(library.transfers.first?.status, .completed)
    XCTAssertTrue(try stagedNames(root).isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testHistoryFailureAfterAcknowledgementKeepsKnownCompletedOutcome() async throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let history = root.appendingPathComponent("transfers.json")
    let backend = LibraryUploadBackend(beforeAcknowledgement: {
      try FileManager.default.removeItem(at: history)
      try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
    })
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    XCTAssertNotNil(enqueue(library, source: source))
    try await waitUntil { library.transfers.first?.status == .completed }
    XCTAssertTrue(library.message?.hasPrefix("Upload complete.") == true)
    XCTAssertTrue(library.message?.contains("history") == true)
    XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(accountID))
    XCTAssertFalse(library.retryLocalCleanup(accountID: accountID))
    XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(accountID))
    try FileManager.default.removeItem(at: history)
    XCTAssertTrue(library.retryLocalCleanup(accountID: accountID))
    XCTAssertFalse(library.pendingLocalRecoveryAccounts.contains(accountID))
    XCTAssertEqual(library.transfers.first?.status, .completed)
    XCTAssertEqual(try readHistory(root).first?.status, .completed)
    XCTAssertTrue(try stagedNames(root).isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testRejectedEnqueueDoesNotInvokeCredentialOrSourceCleanup() throws {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("transfers.json"),
      withIntermediateDirectories: false)
    let library = makeLibrary(root, backend: LibraryUploadBackend())
    library.admit(accountID)
    var calls = 0
    XCTAssertNil(
      enqueue(
        library, source: source,
        credential: {
          calls += 1
          return .bearer("synthetic-token")
        }, sourceFinished: { calls += 1 }))
    XCTAssertEqual(calls, 0)
    XCTAssertTrue(library.transfers.isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testRestoreInterruptsBothUploadStagesAndDecodesLegacyDownloadsWithoutResuming() async throws
  {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let staging = try UploadStaging(root: root.appendingPathComponent("Uploads"))
    let orphan = try await staging.importFile(from: source, accountID: accountID, maximumBytes: 4)
    let entries = [
      entry(.preparing, direction: .upload), entry(.uploading, direction: .upload),
      entry(.downloading),
    ]
    try JSONEncoder().encode(entries).write(to: root.appendingPathComponent("transfers.json"))
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    try library.restore(accounts: [account()])
    XCTAssertEqual(library.transfers.map(\.status), [.interrupted, .interrupted, .interrupted])
    XCTAssertEqual(library.transfers.map(\.transferDirection), [.upload, .upload, .download])
    XCTAssertEqual(try readHistory(root).map(\.status), [.interrupted, .interrupted, .interrupted])
    XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.url.path))
    let snapshot = await backend.snapshot()
    XCTAssertTrue(snapshot.0.isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
  }

  func testRetryRemovesOnlyFailedFinishedCopyAndPreservesActiveUploadAndAcknowledgement()
    async throws
  {
    let root = try temporaryRoot()
    let source = try sourceFile(root)
    let uploads = root.appendingPathComponent("Uploads")
    let moved = root.appendingPathComponent("held-uploads")
    let backend = LibraryUploadBackend(beforeAcknowledgement: {
      // Move only this fixture's private directory. Its leaf inode/content/times
      // stay unchanged, while discard must refuse the newly aliased staging root.
      try FileManager.default.moveItem(at: uploads, to: moved)
      try FileManager.default.createSymbolicLink(at: uploads, withDestinationURL: moved)
    })
    let library = makeLibrary(root, backend: backend)
    let owner = SavedAccount(
      id: "ABCDEFAB-1111-4111-8111-111111111111", server: account().server,
      username: "synthetic", displayName: "Synthetic")
    library.admit(owner.id)
    let gate = LibraryCredentialGate()
    let activeID = try XCTUnwrap(
      library.upload(
        source: source, name: "active.txt",
        destination: space().davRoot.appendingPathComponent("active.txt"), space: space(),
        account: owner,
        credential: { await gate.token() }))
    try await waitUntil { gate.entered }
    let directory = uploads.appendingPathComponent(owner.id.lowercased())
    let activeName = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(atPath: directory.path).first)
    let activeFile = directory.appendingPathComponent(activeName)
    let completedID = try XCTUnwrap(
      library.upload(
        source: source, name: "completed.txt",
        destination: space().davRoot.appendingPathComponent("completed.txt"), space: space(),
        account: owner,
        credential: { .bearer("synthetic-token") }))
    try await waitUntil { library.pendingLocalRecoveryAccounts.contains(owner.id) }
    let completedSnapshot = await backend.snapshot()
    let completedCopy = try XCTUnwrap(completedSnapshot.1)
    XCTAssertEqual(library.transfers.first(where: { $0.id == completedID })?.status, .completed)
    XCTAssertFalse(library.pendingLocalRecoveryAccounts.contains(owner.id.lowercased()))
    XCTAssertFalse(library.retryLocalCleanup(accountID: owner.id))
    XCTAssertTrue(library.pendingLocalRecoveryAccounts.contains(owner.id))
    try FileManager.default.removeItem(at: uploads)
    try FileManager.default.moveItem(at: moved, to: uploads)

    XCTAssertTrue(library.retryLocalCleanup(accountID: owner.id))
    XCTAssertFalse(library.pendingLocalRecoveryAccounts.contains(owner.id))
    XCTAssertFalse(FileManager.default.fileExists(atPath: completedCopy.path))
    XCTAssertEqual(try Data(contentsOf: activeFile), Data("data".utf8))
    XCTAssertEqual(library.transfers.first(where: { $0.id == activeID })?.status, .preparing)
    XCTAssertEqual(try readHistory(root).first(where: { $0.id == completedID })?.status, .completed)
    XCTAssertEqual(try Data(contentsOf: source), Data("data".utf8))
    library.cancel(activeID)
    gate.release()
    try await waitUntil {
      library.transfers.first(where: { $0.id == activeID })?.status == .cancelled
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: activeFile.path))
  }

  func testVersionedNoteReplacementQueuesExactSnapshotAndStrongETag() async throws {
    let root = try temporaryRoot()
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    let original = Data(#"{"type":"doc","content":[]}"#.utf8)
    let snapshot = Data("{ \"type\": \"doc\", \"content\": [] }\r\n".utf8)
    let version = "\"Note-Base.V1+opaque\""
    let item = CloudItem(
      id: "ordinary-note", name: "Notes.ocnote",
      url: space().davRoot.appendingPathComponent("Notes.ocnote"),
      isFolder: false, size: Int64(original.count), modifiedAt: nil, etag: version)
    let note = try VersionedCloudNote(item: item, bytes: original, verifiedETag: version)
      .replacingSnapshot(snapshot)
    let receipt = GeneratedUploadReceipt()
    let id = try XCTUnwrap(
      library.upload(
        generated: note.encodedBytes, maximumBytes: Int64(VersionedCloudNote.maximumBytes),
        contentType: VersionedCloudNote.contentType, name: item.name,
        destination: item.url, space: space(), account: account(),
        condition: .replace(expectedETag: note.baseETag), receipt: receipt,
        credential: { .bearer("synthetic-token") }))
    await library.waitForAccountTask(id)

    let (requests, _, bytes) = await backend.snapshot()
    XCTAssertEqual(requests.map(\.httpMethod), ["PUT"])
    XCTAssertEqual(requests.first?.url, item.url)
    XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "If-Match"), version)
    XCTAssertNil(requests.first?.value(forHTTPHeaderField: "If-None-Match"))
    XCTAssertEqual(
      requests.first?.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
    XCTAssertEqual(bytes, snapshot)
    XCTAssertNotEqual(bytes, original)
    XCTAssertEqual(receipt.result, .uploaded)
    XCTAssertEqual(try readHistory(root).first?.status, .completed)
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  func testQueuedNoteReplacementRefusesLateCredentialAfterEditorRevocation() async throws {
    let root = try temporaryRoot()
    let backend = LibraryUploadBackend()
    let library = makeLibrary(root, backend: backend)
    library.admit(accountID)
    let gate = LibraryCredentialGate()
    let editorAdmission = ScanBatchAdmission()
    let receipt = GeneratedUploadReceipt()
    let id = try XCTUnwrap(
      library.upload(
        generated: Data(#"{"type":"doc","content":[]}"#.utf8),
        maximumBytes: Int64(VersionedCloudNote.maximumBytes),
        contentType: VersionedCloudNote.contentType, name: "Notes.ocnote",
        destination: space().davRoot.appendingPathComponent("Notes.ocnote"),
        space: space(), account: account(), condition: .replace(expectedETag: "\"note-base\""),
        checkAdmission: { try editorAdmission.require() }, receipt: receipt,
        credential: { await gate.token() }))
    do {
      try await waitUntil { gate.entered }
    } catch {
      editorAdmission.revoke()
      gate.release()
      await library.waitForAccountTask(id)
      throw error
    }
    XCTAssertEqual(try stagedNames(root).count, 1)
    editorAdmission.revoke()
    gate.release()
    await library.waitForAccountTask(id)

    let (requests, _, bytes) = await backend.snapshot()
    XCTAssertTrue(requests.isEmpty)
    XCTAssertNil(bytes)
    XCTAssertEqual(receipt.result, .notSent)
    XCTAssertEqual(try readHistory(root).first?.status, .cancelled)
    XCTAssertTrue(try stagedNames(root).isEmpty)
  }

  private func enqueue(
    _ library: FileLibrary, source: URL, name: String = "uploaded.txt", owner: SavedAccount? = nil,
    credential: @escaping @MainActor () async throws -> AccessCredential = {
      .bearer("synthetic-token")
    },
    sourceFinished: @escaping @MainActor () throws -> Void = {}
  ) -> String? {
    library.upload(
      source: source, name: name, destination: space().davRoot.appendingPathComponent(name),
      space: space(), account: owner ?? account(), credential: credential,
      sourceFinished: sourceFinished)
  }

  private func makeLibrary(_ root: URL, backend: LibraryUploadBackend) -> FileLibrary {
    FileLibrary(storageRoot: root, uploader: FileUploader(transport: backend, preflight: backend))
  }

  private func account() -> SavedAccount {
    SavedAccount(
      id: accountID, server: URL(string: "https://cloud.example.test")!, username: "synthetic",
      displayName: "Synthetic")
  }

  private func space() -> CloudSpace {
    CloudSpace(
      id: "personal", name: "Personal",
      davRoot: URL(string: "https://cloud.example.test/dav/spaces/personal")!, rootItemID: "root")
  }

  private func entry(_ status: TransferEntry.Status, direction: TransferEntry.Direction? = nil)
    -> TransferEntry
  {
    let item = CloudItem(
      id: UUID().uuidString, name: "file.txt",
      url: space().davRoot.appendingPathComponent("file.txt"),
      isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    return TransferEntry(
      id: UUID().uuidString, accountID: accountID, item: item, space: space(), startedAt: Date(),
      status: status, received: 2, direction: direction)
  }

  private func readHistory(_ root: URL) throws -> [TransferEntry] {
    try JSONDecoder().decode(
      [TransferEntry].self, from: Data(contentsOf: root.appendingPathComponent("transfers.json")))
  }

  private func stagedNames(_ root: URL) throws -> [String] {
    let directory = root.appendingPathComponent("Uploads").appendingPathComponent(accountID)
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: directory.path)
  }

  private func sourceFile(_ root: URL) throws -> URL {
    let source = root.appendingPathComponent("source.txt")
    try Data("data".utf8).write(to: source)
    return source
  }

  private func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath().standardizedFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }

  private func waitUntil(_ predicate: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(await predicate()) {
      guard ContinuousClock.now < deadline else {
        XCTFail("Transfer did not reach its expected state")
        throw FixtureError.timeout
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
