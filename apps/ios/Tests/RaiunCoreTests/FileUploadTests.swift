import Darwin
import Foundation
import Synchronization
import XCTest

@testable import RaiunCore

private actor UploadFixture: FileUploadTransport, HTTPTransport {
  enum Finish: Sendable { case success, cancelled, networkFailure, replaceSource }
  let headStatus: Int
  let subsequentHeadStatus: Int?
  let headURL: URL?
  let headBody: Data
  let status: Int
  let responseURL: URL?
  let responseBytes: Int
  let changeDuringPreflight: URL?
  let finish: Finish
  let progressValues: [FileUploadProgress]
  let onPreflight: @Sendable () -> Void
  private var requests: [URLRequest] = []
  private var sourceURLs: [URL] = []

  init(
    headStatus: Int = 404, subsequentHeadStatus: Int? = nil,
    headURL: URL? = nil, headBody: Data = Data(),
    status: Int = 201, responseURL: URL? = nil,
    responseBytes: Int = 0, changeDuringPreflight: URL? = nil, finish: Finish = .success,
    progressValues: [FileUploadProgress] = [], onPreflight: @escaping @Sendable () -> Void = {}
  ) {
    self.headStatus = headStatus
    self.subsequentHeadStatus = subsequentHeadStatus
    self.headURL = headURL
    self.headBody = headBody
    self.status = status
    self.responseURL = responseURL
    self.responseBytes = responseBytes
    self.changeDuringPreflight = changeDuringPreflight
    self.finish = finish
    self.progressValues = progressValues
    self.onPreflight = onPreflight
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    if let source = changeDuringPreflight {
      try Data("changed".utf8).write(to: source, options: .atomic)
    }
    onPreflight()
    let status = requests.count > 1 ? subsequentHeadStatus ?? headStatus : headStatus
    return HTTPResponse(status: status, body: headBody, url: headURL ?? request.url)
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int)
    async throws -> FileUploadResponse
  {
    requests.append(request)
    sourceURLs.append(source)
    XCTAssertEqual(maximumResponseBytes, 64 * 1_024)
    switch finish {
    case .success: break
    case .cancelled: throw URLError(.cancelled)
    case .networkFailure: throw URLError(.networkConnectionLost)
    case .replaceSource: try Data("abcdef".utf8).write(to: source, options: .atomic)
    }
    return FileUploadResponse(
      url: responseURL ?? request.url!, status: status, receivedBytes: responseBytes)
  }

  func captured() -> ([URLRequest], [URL]) { (requests, sourceURLs) }

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    for value in progressValues { await progress(value) }
    return try await upload(request, from: source, maximumResponseBytes: maximumResponseBytes)
  }
}

private actor CapturedUploadProgress {
  private var values: [FileUploadProgress] = []
  func append(_ value: FileUploadProgress) { values.append(value) }
  func snapshot() -> [FileUploadProgress] { values }
}

final class FileUploadTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private let root = URL(string: "https://cloud.example.test/dav/spaces/space")!

  func testProgressRequirementDispatchesThroughExistentialWithoutInventingCompletionBytes()
    async throws
  {
    let source = try preparedSource()
    let expected = FileUploadProgress(sent: 2, total: 6)
    let fixture = UploadFixture(progressValues: [expected])
    let transport: any FileUploadTransport = fixture
    let captured = CapturedUploadProgress()
    let response = try await FileUploader(transport: transport, preflight: fixture).upload(
      request: request(), source: source, progress: { await captured.append($0) })
    XCTAssertEqual(response.status, 201)
    let values = await captured.snapshot()
    XCTAssertEqual(values, [expected], "Server success must not fabricate a full-body callback.")
  }

  func testCreateRequiresAuthenticatedAbsentPreflightThenConditionalFileUpload() async throws {
    let source = try preparedSource()
    let fixture = UploadFixture()
    let uploader = FileUploader(transport: fixture, preflight: fixture)
    let response = try await uploader.upload(request: request(), source: source)
    XCTAssertEqual(response.status, 201)
    let (requests, sources) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT"])
    XCTAssertEqual(requests[0].url, requests[1].url)
    XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Cache-Control"), "no-cache")
    XCTAssertNil(requests[0].value(forHTTPHeaderField: "Content-Length"))
    XCTAssertNil(requests[0].value(forHTTPHeaderField: "If-None-Match"))
    XCTAssertEqual(requests[1].value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(requests[1].httpBody)
    XCTAssertNil(requests[1].httpBodyStream)
    XCTAssertEqual(sources, [source.resolvingSymlinksInPath()])
    XCTAssertEqual(try Data(contentsOf: source), Data("abcdef".utf8))
  }

  func testCreateOnlyHeadAndPutKeepUnmeteredRequestPolicy() async throws {
    let source = try preparedSource()
    let account = CloudAccount(id: "account", server: server, displayName: "Synthetic")
    let space = CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root")
    let client = OpenCloudClient(account: account, networkPolicy: .unmeteredOnly)
    let request = try client.uploadRequest(
      to: root.appendingPathComponent("file.txt"), in: space, length: 6,
      contentType: "text/plain", condition: .createOnly, credential: .bearer("synthetic-token"))
    let fixture = UploadFixture()

    _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
      request: request, source: source)

    let (requests, _) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT"])
    XCTAssertTrue(requests.allSatisfy { !$0.allowsCellularAccess })
    #if canImport(Darwin)
      XCTAssertTrue(requests.allSatisfy { !$0.allowsExpensiveNetworkAccess })
    #endif
  }

  func testPickerConflictReviewChecksOriginalAndTheApprovedNameWithoutSendingPUT() async throws {
    let original = try request()
    let client = OpenCloudClient(
      account: CloudAccount(id: "account", server: server, displayName: "Synthetic"))
    let space = CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root")
    let approvedURL = try client.childURL(name: "original (1).txt", parent: root, in: space)
    let approved = try client.uploadRequest(
      to: approvedURL, in: space, length: 6, contentType: "text/plain",
      condition: .createOnly, credential: .bearer("synthetic-token"))
    let originalFixture = UploadFixture(headStatus: 200)
    let originalUploader = FileUploader(transport: originalFixture, preflight: originalFixture)
    let occupied = try await originalUploader.createDestinationIsOccupied(original)
    XCTAssertTrue(occupied)
    let (originalRequests, originalSources) = await originalFixture.captured()
    XCTAssertEqual(originalRequests.map(\.httpMethod), ["HEAD"])
    XCTAssertEqual(originalRequests.first?.url, original.url)
    XCTAssertTrue(originalSources.isEmpty)

    let approvedFixture = UploadFixture()
    let uploader = FileUploader(transport: approvedFixture, preflight: approvedFixture)
    let alternateOccupied = try await uploader.createDestinationIsOccupied(approved)
    XCTAssertFalse(alternateOccupied)
    let source = try preparedSource()
    _ = try await uploader.upload(request: approved, source: source)
    let (approvedRequests, approvedSources) = await approvedFixture.captured()
    XCTAssertEqual(approvedRequests.map(\.httpMethod), ["HEAD", "HEAD", "PUT"])
    XCTAssertEqual(approvedRequests.compactMap(\.url), [approvedURL, approvedURL, approvedURL])
    XCTAssertEqual(approvedRequests.last?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(approvedRequests.last?.value(forHTTPHeaderField: "If-Match"))
    XCTAssertEqual(approvedSources, [source.resolvingSymlinksInPath()])
  }

  func testNewCollisionAfterApprovedNameCheckDoesNotSubmitPUT() async throws {
    let fixture = UploadFixture(subsequentHeadStatus: 204)
    let uploader = FileUploader(transport: fixture, preflight: fixture)
    let approved = try request()
    let occupied = try await uploader.createDestinationIsOccupied(approved)
    XCTAssertFalse(occupied)
    do {
      _ = try await uploader.upload(request: approved, source: preparedSource())
      XCTFail("The alternate became occupied before the upload")
    } catch {
      XCTAssertEqual(error as? FileUploadError, .destinationOccupied)
    }
    let (requests, sources) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "HEAD"])
    XCTAssertEqual(requests.map(\.url), [approved.url, approved.url])
    XCTAssertTrue(sources.isEmpty)
  }

  func testPickerConflictReviewRejectsAmbiguousOrReplacementChecksWithoutUploading() async throws {
    let invalidRequests = [
      try request(), try request(), try request(condition: .replace(expectedETag: "\"v1\"")),
    ]
    let fixtures = [
      UploadFixture(headStatus: 403), UploadFixture(headStatus: 200, headURL: root),
      UploadFixture(headStatus: 200),
    ]
    for (index, fixture) in fixtures.enumerated() {
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture)
          .createDestinationIsOccupied(invalidRequests[index])
        XCTFail("An untrustworthy request or response produced a conflict decision")
      } catch {
        if index == 0 { XCTAssertEqual(error as? CloudError, .http(403)) }
        if index == 1 { XCTAssertEqual(error as? FileUploadError, .invalidResponse) }
        if index == 2 { XCTAssertEqual(error as? FileUploadError, .invalidRequest) }
      }
      let (requests, sources) = await fixture.captured()
      XCTAssertEqual(requests.map(\.httpMethod), index == 2 ? [] : ["HEAD"])
      XCTAssertTrue(sources.isEmpty)
    }
  }

  func testRevocationDuringPreflightDoesNotStartPUT() async throws {
    let source = try preparedSource()
    let admitted = Mutex(true)
    let fixture = UploadFixture(onPreflight: { admitted.withLock { $0 = false } })
    do {
      _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
        request: request(), source: source,
        checkAdmission: {
          guard admitted.withLock({ $0 }) else { throw CancellationError() }
        })
      XCTFail("A revoked upload reached PUT")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let (requests, sources) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD"])
    XCTAssertTrue(sources.isEmpty)
  }

  func testReplacementSendsOnlyStrongConditionalPutAndSupportsEmptyFiles() async throws {
    for length in [0, 6] {
      let source = try preparedSource(content: length == 0 ? "" : "abcdef")
      let fixture = UploadFixture(status: 204)
      _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
        request: request(length: Int64(length), condition: .replace(expectedETag: "\"v1\"")),
        source: source)
      let (requests, sources) = await fixture.captured()
      XCTAssertEqual(requests.map(\.httpMethod), ["PUT"])
      XCTAssertEqual(requests[0].value(forHTTPHeaderField: "If-Match"), "\"v1\"")
      XCTAssertEqual(sources.count, 1)
      XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
  }

  func testExistingOrUncertainPreflightNeverSendsSource() async throws {
    for status in [200, 204, 206, 207, 301, 401, 403, 405, 500] {
      let source = try preparedSource()
      let fixture = UploadFixture(headStatus: status)
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
          request: request(), source: source)
        XCTFail("Non-404 preflight admitted an upload")
      } catch {
        if [200, 204].contains(status) {
          XCTAssertEqual(error as? FileUploadError, .destinationOccupied)
        } else {
          XCTAssertEqual(error as? CloudError, .http(status))
        }
      }
      let (requests, sources) = await fixture.captured()
      XCTAssertEqual(requests.map(\.httpMethod), ["HEAD"])
      XCTAssertTrue(sources.isEmpty)
      XCTAssertEqual(try Data(contentsOf: source), Data("abcdef".utf8))
    }
  }

  func testForeignPreflightResponseCannotEstablishAbsenceOrOccupancy() async throws {
    let source = try preparedSource()
    let anotherItem = root.appendingPathComponent("different.txt")
    for status in [200, 404] {
      let fixture = UploadFixture(headStatus: status, headURL: anotherItem)
      let submitted = Mutex(false)
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
          request: request(), source: source, willSubmit: { submitted.withLock { $0 = true } })
        XCTFail("A response for a different file was accepted")
      } catch {
        XCTAssertEqual(error as? FileUploadError, .invalidResponse)
      }
      let (requests, sources) = await fixture.captured()
      XCTAssertEqual(requests.map(\.httpMethod), ["HEAD"])
      XCTAssertTrue(sources.isEmpty)
      XCTAssertFalse(submitted.withLock { $0 })
    }
  }

  func testNonemptyHeadCannotAuthorizeThePut() async throws {
    let source = try preparedSource()
    let fixture = UploadFixture(headBody: Data("unexpected".utf8))
    do {
      _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
        request: request(), source: source)
      XCTFail("A malformed preflight admitted a PUT")
    } catch {
      XCTAssertEqual(error as? FileUploadError, .invalidResponse)
    }
    let (requests, sources) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD"])
    XCTAssertTrue(sources.isEmpty)
  }

  func testInvalidConditionsBodiesAndDestinationsAreRejectedBeforeNetwork() async throws {
    let source = try preparedSource()
    var invalid: [URLRequest] = []
    for (header, value) in [
      ("If-None-Match", ""), ("If-Match", "W/\"v1\""), ("Cookie", "synthetic=1"),
      ("Content-Length", "7"), ("Content-Range", "bytes 0-5/6"), ("Transfer-Encoding", "chunked"),
    ] {
      var valueRequest = try request()
      valueRequest.setValue(value, forHTTPHeaderField: header)
      invalid.append(valueRequest)
    }
    var body = try request()
    body.httpBody = Data("abcdef".utf8)
    invalid.append(body)
    for destination in [
      "http://cloud.example.test/file", "https://cloud.example.test/folder.VAULT/file",
    ] {
      var value = try request()
      value.url = URL(string: destination)!
      invalid.append(value)
    }
    for request in invalid {
      let fixture = UploadFixture()
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
          request: request, source: source)
        XCTFail("Invalid request admitted")
      } catch { XCTAssertTrue(error is FileUploadError || error is CloudError) }
      let (requests, _) = await fixture.captured()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testSymlinkDirectoryMissingFileAndFifoAreRefusedWithoutOpeningNetwork() async throws {
    let source = try preparedSource()
    let directory = source.deletingLastPathComponent()
    let symlink = directory.appendingPathComponent("symlink")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: source)
    let fifo = directory.appendingPathComponent("fifo")
    XCTAssertEqual(Darwin.mkfifo(fifo.path, 0o600), 0)
    for value in [symlink, directory, directory.appendingPathComponent("missing"), fifo] {
      let fixture = UploadFixture()
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
          request: request(), source: value)
        XCTFail("Nonregular source admitted")
      } catch { XCTAssertEqual(error as? FileUploadError, .invalidSource) }
      let (requests, _) = await fixture.captured()
      XCTAssertTrue(requests.isEmpty)
    }
    XCTAssertEqual(try Data(contentsOf: source), Data("abcdef".utf8))
  }

  func testSourceChangedDuringPreflightNeverReachesUpload() async throws {
    let source = try preparedSource()
    let fixture = UploadFixture(changeDuringPreflight: source)
    do {
      _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
        request: request(), source: source)
      XCTFail("Changed source uploaded")
    } catch { XCTAssertEqual(error as? FileUploadError, .sourceChanged) }
    let (requests, sources) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD"])
    XCTAssertTrue(sources.isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("changed".utf8))
  }

  func testSameLengthReplacementDuringUploadCannotBeReportedAsVerifiedSuccess() async throws {
    let source = try preparedSource()
    let fixture = UploadFixture(finish: .replaceSource)
    do {
      _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
        request: request(), source: source)
      XCTFail("Replaced source reported as unchanged")
    } catch { XCTAssertEqual(error as? FileUploadError, .sourceChanged) }
    let (requests, _) = await fixture.captured()
    XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT"])
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
  }

  func testFailureConflictAndCancellationPreserveSourceAndNeverRetryPut() async throws {
    for (status, finish) in [
      (412, UploadFixture.Finish.success), (201, .networkFailure), (201, .cancelled),
    ] {
      let source = try preparedSource()
      let fixture = UploadFixture(status: status, finish: finish)
      let submitted = Mutex(false)
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
          request: request(), source: source, willSubmit: { submitted.withLock { $0 = true } })
        XCTFail("Failed upload succeeded")
      } catch {
        switch finish {
        case .cancelled: XCTAssertTrue(error is CancellationError)
        case .networkFailure: XCTAssertEqual(error as? CloudError, .network)
        default: XCTAssertEqual(error as? CloudError, .http(412))
        }
      }
      let (requests, _) = await fixture.captured()
      XCTAssertEqual(requests.map(\.httpMethod), ["HEAD", "PUT"])
      XCTAssertTrue(submitted.withLock { $0 })
      XCTAssertEqual(try Data(contentsOf: source), Data("abcdef".utf8))
    }
  }

  func testUnexpectedOriginPathAndOversizedResponseNeverReportSuccess() async throws {
    for (url, bytes) in [
      ("https://other.example.test/dav/spaces/space/file.txt", 0),
      ("https://cloud.example.test/dav/spaces/space/other.txt", 0),
      ("https://cloud.example.test/dav/spaces/space/file.txt", 65_537),
    ] {
      let source = try preparedSource()
      let fixture = UploadFixture(responseURL: URL(string: url), responseBytes: bytes)
      do {
        _ = try await FileUploader(transport: fixture, preflight: fixture).upload(
          request: request(), source: source)
        XCTFail("Invalid response admitted")
      } catch { XCTAssertTrue(error is CloudError || error is FileUploadError) }
      XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
  }

  func testAlreadyCancelledTaskSendsNoPreflightOrUpload() async throws {
    let source = try preparedSource()
    let fixture = UploadFixture()
    let uploader = FileUploader(transport: fixture, preflight: fixture)
    let request = try request()
    let operation = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await uploader.upload(request: request, source: source)
    }
    do {
      _ = try await operation.value
      XCTFail("Cancelled task uploaded")
    } catch { XCTAssertTrue(error is CancellationError) }
    let (requests, sources) = await fixture.captured()
    XCTAssertTrue(requests.isEmpty)
    XCTAssertTrue(sources.isEmpty)
    XCTAssertEqual(try Data(contentsOf: source), Data("abcdef".utf8))
  }

  func testResponseCounterBoundsDeclaredAndChunkedBodiesWithoutBuffering() throws {
    var counter = UploadResponseCounter(maximum: 6)
    XCTAssertNoThrow(try counter.acceptDeclaredLength(-1))
    XCTAssertThrowsError(try counter.acceptDeclaredLength(7)) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
    try counter.consume(3)
    try counter.consume(3)
    XCTAssertEqual(counter.received, 6)
    XCTAssertThrowsError(try counter.consume(1)) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
    XCTAssertEqual(counter.received, 6)
  }

  func testStagedSyncBodyProvidesBytesOnce() throws {
    let source = try preparedSource()
    var body = SingleUseUploadBody(try UploadSource(source, expectedLength: 6))
    XCTAssertFalse(body.wasRequested)
    let stream = try body.take(from: 0)
    stream.open()
    defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 6)
    XCTAssertEqual(stream.read(&buffer, maxLength: buffer.count), 6)
    XCTAssertEqual(Data(buffer), Data("abcdef".utf8))
    XCTAssertTrue(body.wasRequested)
    for offset: Int64 in [0, 1, 6] {
      XCTAssertThrowsError(try body.take(from: offset)) {
        XCTAssertEqual($0 as? FileUploadError, .bodyReplayRefused)
      }
    }
  }

  func testStagedSyncBodyRefusesOffsetWithoutReadingAndRejectsChangedFile() throws {
    let source = try preparedSource()
    var body = SingleUseUploadBody(try UploadSource(source, expectedLength: 6))
    XCTAssertThrowsError(try body.take(from: 1)) {
      XCTAssertEqual($0 as? FileUploadError, .bodyReplayRefused)
    }
    XCTAssertFalse(body.wasRequested)
    try Data("change".utf8).write(to: source, options: .atomic)
    XCTAssertThrowsError(try body.take(from: 0)) {
      XCTAssertEqual($0 as? FileUploadError, .sourceChanged)
    }
    XCTAssertThrowsError(try body.take(from: 0)) {
      XCTAssertEqual($0 as? FileUploadError, .bodyReplayRefused)
    }
  }

  func testStagedSyncBodySupportsAnEmptyFile() throws {
    let source = try preparedSource(content: "")
    var body = SingleUseUploadBody(try UploadSource(source, expectedLength: 0))
    let stream = try body.take(from: 0)
    stream.open()
    defer { stream.close() }
    var byte: UInt8 = 0
    XCTAssertEqual(stream.read(&byte, maxLength: 1), 0)
    XCTAssertThrowsError(try body.take(from: 0))
  }

  private func preparedSource(content: String = "abcdef") throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("prepared")
    try Data(content.utf8).write(to: source)
    return source
  }

  private func request(length: Int64 = 6, condition: UploadCondition = .createOnly) throws
    -> URLRequest
  {
    let account = CloudAccount(id: "synthetic-account", server: server, displayName: "Synthetic")
    let space = CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root")
    return try OpenCloudClient(account: account).uploadRequest(
      to: root.appendingPathComponent("file.txt"), in: space, length: length,
      contentType: "text/plain", condition: condition, credential: .bearer("synthetic-token"))
  }
}
