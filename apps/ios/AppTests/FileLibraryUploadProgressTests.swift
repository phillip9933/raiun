import Foundation
import RaiunCore
import XCTest

@testable import Raiun

/// Deliberately delivers progress after cancellation and after its response.
private actor HeldUploadProgressBackend: FileUploadTransport, HTTPTransport {
  private var progress: (@Sendable (FileUploadProgress) async -> Void)?
  private var response: CheckedContinuation<Void, Never>?

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    HTTPResponse(status: 404, body: Data(), url: request.url)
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
    self.progress = progress
    await withCheckedContinuation { response = $0 }
    return FileUploadResponse(url: try XCTUnwrap(request.url), status: 201, receivedBytes: 0)
  }

  var entered: Bool { progress != nil }
  func emit(_ sent: Int64, total: Int64 = 4) async {
    await progress?(FileUploadProgress(sent: sent, total: total))
  }

  func release() {
    response?.resume()
    response = nil
  }
}

@MainActor
final class FileLibraryUploadProgressTests: XCTestCase {
  private let accountID = "11111111-1111-4111-8111-111111111111"

  func testFullSentBodyRemainsUploadingUntilValidatedResponseAndProgressIsEphemeral()
    async throws
  {
    let (library, backend, id, root) = try enqueue()
    try await waitUntil { await backend.entered }
    XCTAssertEqual(library.transfers.first?.received, 4, "Preparation bytes retain their meaning.")
    let historyBeforeProgress = try Data(contentsOf: root.appendingPathComponent("transfers.json"))
    await backend.emit(2)
    XCTAssertEqual(library.uploadProgress[id], FileUploadProgress(sent: 2, total: 4))
    for invalid in [(-1, 4), (5, 4), (1, 4), (3, 3)] {
      await backend.emit(Int64(invalid.0), total: Int64(invalid.1))
      XCTAssertEqual(library.uploadProgress[id]?.sent, 2)
    }
    await backend.emit(4)
    XCTAssertEqual(library.uploadProgress[id], FileUploadProgress(sent: 4, total: 4))
    XCTAssertEqual(library.transfers.first?.status, .uploading)
    let history = try Data(contentsOf: root.appendingPathComponent("transfers.json"))
    XCTAssertEqual(
      try JSONDecoder().decode([TransferEntry].self, from: history).first?.status, .uploading)
    XCTAssertEqual(history, historyBeforeProgress, "Progress must not write transfer history.")
    await backend.release()
    await library.waitForAccountTask(id)
    XCTAssertEqual(library.transfers.first?.status, .completed)
    XCTAssertNil(library.uploadProgress[id])
    await backend.emit(4)
    XCTAssertNil(library.uploadProgress[id], "A completed transfer must reject late callbacks.")
  }

  func testCancellationAndAccountRemovalRejectLateSentBytes() async throws {
    for removingAccount in [false, true] {
      let (library, backend, id, _) = try enqueue()
      try await waitUntil { await backend.entered }
      await backend.emit(1)
      if removingAccount {
        let removal = Task { await library.cancelAll(accountID: self.accountID) }
        try await waitUntil { !library.isAccountAdmitted(accountID) }
        await backend.emit(4)
        XCTAssertNil(library.uploadProgress[id])
        await backend.release()
        await removal.value
        library.forgetRemovedAccount(accountID)
        await backend.emit(4)
        XCTAssertTrue(library.transfers.isEmpty)
      } else {
        library.cancel(id)
        await backend.emit(4)
        XCTAssertEqual(library.uploadProgress[id]?.sent, 1)
        await backend.release()
        await library.waitForAccountTask(id)
        XCTAssertEqual(library.transfers.first?.status, .cancelled)
        await backend.emit(4)
      }
      XCTAssertNil(library.uploadProgress[id])
    }
  }

  private func enqueue() throws -> (FileLibrary, HeldUploadProgressBackend, String, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath().standardizedFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("synthetic.txt")
    try Data("data".utf8).write(to: source)
    let server = URL(string: "https://cloud.example.test")!
    let account = SavedAccount(
      id: accountID, server: server, username: "synthetic", displayName: "Synthetic")
    let space = CloudSpace(
      id: "personal", name: "Personal",
      davRoot: server.appendingPathComponent("dav/spaces/personal", isDirectory: true),
      rootItemID: "root")
    let backend = HeldUploadProgressBackend()
    let library = FileLibrary(
      storageRoot: root, uploader: FileUploader(transport: backend, preflight: backend))
    library.admit(accountID)
    let id = try XCTUnwrap(
      library.upload(
        source: source, name: "uploaded.txt",
        destination: space.davRoot.appendingPathComponent("uploaded.txt"), space: space,
        account: account, credential: { .bearer("synthetic-only") }))
    return (library, backend, id, root)
  }

  private func waitUntil(_ predicate: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(await predicate()) {
      guard ContinuousClock.now < deadline else {
        XCTFail("Synthetic upload did not reach the expected state.")
        throw URLError(.timedOut)
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
