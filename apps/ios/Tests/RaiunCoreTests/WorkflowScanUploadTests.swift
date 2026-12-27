import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class WorkflowScanUploadTests: XCTestCase {
  func testSingleAndBatchNamesUseTheSamePinnedUploadAndReadback() async throws {
    for name in ["Scan.pdf", "Review 01.jpg", "Review 02.jpg"] {
      let server = PinnedScanFixture(name: name)
      let upload = try await server.target()
      XCTAssertEqual(
        upload.logicalURL, PinnedScanFixture.logicalFolder.appendingPathComponent(name))
      try await transfer(upload, via: server)
      let events = await server.contentRequests
      let address = await server.addressedFile
      XCTAssertEqual(events.map(\.httpMethod), ["HEAD", "PUT", "GET"])
      XCTAssertTrue(events.allSatisfy { $0.url == address })
      XCTAssertEqual(events[1].value(forHTTPHeaderField: "If-None-Match"), "*")
      XCTAssertEqual(events[2].value(forHTTPHeaderField: "If-Match"), "\"scan\"")
      let targetChecks = await server.folderChecks
      XCTAssertEqual(targetChecks, 4)
    }
  }

  func testPathOrPermissionChangeAfterHeadPreventsPut() async throws {
    for change: PinnedScanFixture.Change in [.replaceAfterHead, .denyAfterHead, .wrongAlias] {
      let server = PinnedScanFixture(change: change)
      do {
        try await transfer(server.target(), via: server)
        XCTFail("Changed folder passed the upload checks")
      } catch {
        let methods = await server.contentRequests.map(\.httpMethod)
        XCTAssertFalse(methods.contains("PUT"))
        XCTAssertFalse(methods.contains("GET"))
      }
    }
  }

  func testMoveAfterLastCheckCannotRedirectPutToReplacementFolder() async throws {
    let server = PinnedScanFixture(change: .replaceDuringPut)
    do {
      try await transfer(server.target(), via: server)
      XCTFail("A replaced logical folder cannot be reported as uploaded")
    } catch {
      let writes = await server.writtenFolderIDs
      XCTAssertEqual(writes, [PinnedScanFixture.folderID])
      let methods = await server.contentRequests.map(\.httpMethod)
      XCTAssertEqual(methods, ["HEAD", "PUT"])
    }
  }

  func testWrongReadbackAtThePinnedDestinationFailsVerification() async throws {
    let server = PinnedScanFixture(change: .corruptReadback)
    do {
      try await transfer(server.target(), via: server)
      XCTFail("A same-size readback with different content cannot confirm upload")
    } catch let error as FileDownloadError {
      XCTAssertEqual(error, .versionMismatch)
      let methods = await server.contentRequests.map(\.httpMethod)
      XCTAssertEqual(methods, ["HEAD", "PUT", "GET"])
    }
  }

  func testRejectsUnqualifiedForeignAndRootIdentitiesForNestedInbox() throws {
    for id in ["folder", "other$space!folder", "storage$space!space", "storage$space!%2Ffolder"] {
      let binding = try PinnedScanFixture.binding(id: id)
      XCTAssertThrowsError(
        try WorkflowScanUpload(
          binding: binding, name: "Scan.pdf", account: PinnedScanFixture.account))
    }
  }

  private func transfer(_ upload: WorkflowScanUpload, via server: PinnedScanFixture) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("payload")
    try PinnedScanFixture.bytes.write(to: source)
    try await upload.transfer(
      source: source, length: Int64(PinnedScanFixture.bytes.count), contentType: "application/pdf",
      credential: PinnedScanFixture.credential,
      client: OpenCloudClient(account: PinnedScanFixture.account, transport: server),
      uploader: FileUploader(transport: server, preflight: server), checkAdmission: {},
      requireCurrent: {}, willSubmit: {}, start: {}, progress: { _ in })
  }
}

private actor PinnedScanFixture: HTTPTransport, FileUploadTransport, FileDownloadTransport {
  enum Change {
    case none, replaceAfterHead, denyAfterHead, replaceDuringPut, wrongAlias, corruptReadback
  }

  static let account = CloudAccount(
    id: "test-account", server: URL(string: "https://cloud.example.test/install")!,
    displayName: "Synthetic")
  static let space = CloudSpace(
    id: "storage$space", name: "Work",
    davRoot: account.server.appendingPathComponent("dav/spaces/storage$space"),
    rootItemID: "storage$space!space", isProject: true)
  static let folderID = "storage$space!inbox"
  static let logicalFolder = space.davRoot.appendingPathComponent("Incoming")
  static let addressedFolder = account.server.appendingPathComponent(
    "dav/spaces/" + folderID, isDirectory: true)
  static let bytes = Data("original scan bytes".utf8)
  static let credential = AccessCredential.bearer("synthetic-test-token")

  let name: String
  let change: Change
  var addressedFile: URL { Self.addressedFolder.appendingPathComponent(name) }
  private(set) var contentRequests: [URLRequest] = []
  private(set) var writtenFolderIDs: [String] = []
  private(set) var folderChecks = 0
  private var logicalID = PinnedScanFixture.folderID
  private var logicalPermissions = "CK"
  private var written: Data?

  init(name: String = "Scan.pdf", change: Change = .none) {
    self.name = name
    self.change = change
  }

  static func binding(id: String = folderID) throws -> WorkflowFolderBinding {
    try WorkflowFolderBinding(
      role: .inbox, account: account, space: space, folder: logicalFolder, folderID: id)
  }

  func target() throws -> WorkflowScanUpload {
    try WorkflowScanUpload(binding: Self.binding(), name: name, account: Self.account)
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    let url = try XCTUnwrap(request.url)
    if request.httpMethod == "HEAD" {
      contentRequests.append(request)
      guard url == addressedFile else { throw CloudError.invalidEndpoint }
      if change == .replaceAfterHead { logicalID = "storage$space!replacement" }
      if change == .denyAfterHead { logicalPermissions = "R" }
      return HTTPResponse(status: 404, body: Data(), url: url)
    }
    if request.httpMethod == "GET" {
      let data = try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": Self.space.id, "name": Self.space.name, "driveType": "project",
            "root": ["id": Self.space.rootItemID, "webDavUrl": Self.space.davRoot.absoluteString],
          ]
        ]
      ])
      return HTTPResponse(status: 200, body: data, url: url)
    }
    guard request.httpMethod == "PROPFIND" else { throw CloudError.invalidResponse }
    let row: String
    switch url {
    case Self.space.davRoot:
      row = folder(url, id: Self.space.rootItemID)
    case Self.logicalFolder:
      folderChecks += 1
      row = folder(url, id: logicalID, permissions: logicalPermissions)
    case Self.addressedFolder:
      row = SearchFixtures.row(
        escapedAddress(url), id: change == .wrongAlias ? "storage$space!another" : Self.folderID,
        folder: true, extra: "<oc:permissions>CK</oc:permissions><oc:name>Incoming</oc:name>")
    case addressedFile:
      guard let written else { throw CloudError.invalidResponse }
      row = SearchFixtures.row(
        escapedAddress(url), id: "storage$space!newscan",
        extra:
          "<d:getcontentlength>\(written.count)</d:getcontentlength><d:getetag>\"scan\"</d:getetag>"
      )
    default: throw CloudError.invalidEndpoint
    }
    return HTTPResponse(status: 207, body: SearchFixtures.document([row]), url: url)
  }

  private func folder(_ url: URL, id: String, permissions: String = "CK") -> String {
    SearchFixtures.row(
      url.absoluteString, id: id, folder: true,
      extra: "<oc:permissions>\(permissions)</oc:permissions>")
  }

  private func escapedAddress(_ url: URL) -> String {
    url.absoluteString.replacingOccurrences(of: "!", with: "%21")
  }

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int
  ) async throws -> FileUploadResponse {
    throw CloudError.invalidResponse
  }

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    let url = try XCTUnwrap(request.url)
    if change == .replaceDuringPut { logicalID = "storage$space!replacement" }
    try await start?()
    contentRequests.append(request)
    // The fake server resolves an identity address independently of the changed logical path.
    let targetID = url == addressedFile ? Self.folderID : logicalID
    writtenFolderIDs.append(targetID)
    written = try Data(contentsOf: source)
    return FileUploadResponse(url: url, status: 201, receivedBytes: 0, etag: "\"scan\"")
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    contentRequests.append(request)
    let url = try XCTUnwrap(request.url)
    guard let written, url == addressedFile else { throw CloudError.invalidResponse }
    try await validate(
      FileDownloadMetadata(
        url: url, status: 200,
        headers: ["ETag": "\"scan\"", "Content-Length": String(written.count)]))
    let bytes = change == .corruptReadback ? Data(repeating: 0, count: written.count) : written
    try await consume(bytes)
  }
}
