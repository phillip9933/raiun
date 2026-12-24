import CryptoKit
import Foundation
import XCTest

@testable import RaiunCore

final class EncryptedVaultCopyTests: XCTestCase {
  func testSameAndDifferentParentsAreCheckedAndOnlyReviewedCopyIsWritten() async throws {
    for sameParent in [true, false] {
      let fixture = try await CopyFixture(sameParent: sameParent)
      let proposal = try fixture.proposal(label: sameParent ? "README" : "Notes.v2.md")
      XCTAssertEqual(proposal.label, sameParent ? "README" : "Notes.v2.md")
      XCTAssertTrue(proposal.name.hasPrefix(sameParent ? "README-" : "Notes.v2-"))
      XCTAssertEqual((proposal.name as NSString).pathExtension, sameParent ? "" : "md")
      try await fixture.copy(proposal)
      let actions = await fixture.transport.actions
      XCTAssertEqual(
        actions, ["PROPFIND", "RECHECK ORIGINAL", "PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET"])
      let put = await fixture.transport.submitted
      XCTAssertEqual(put?.url, fixture.target)
      XCTAssertNotEqual(put?.url, fixture.original.url)
      XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
      XCTAssertNil(put?.value(forHTTPHeaderField: "If-Match"))
      let get = await fixture.transport.readback
      XCTAssertEqual(get?.url, fixture.target)
      XCTAssertEqual(get?.value(forHTTPHeaderField: "If-Match"), "\"created\"")
    }
  }

  func testStaleOriginalRefusesBeforeReservation() async throws {
    for scenario: CopyTransport.Scenario in [
      .sourceID, .sourceName, .sourceSize, .sourceVersion, .partialSource,
    ] {
      let fixture = try await CopyFixture(scenario: scenario)
      do {
        try await fixture.copy(fixture.proposal())
        XCTFail("Stale original was copied: \(scenario)")
      } catch {
        let actions = await fixture.transport.actions
        XCTAssertEqual(actions, ["PROPFIND", "RECHECK ORIGINAL", "PROPFIND"])
      }
    }
  }

  func testWrongParentDigestAndOriginalTargetRefuseBeforeReservation() async throws {
    for scenario: CopyTransport.Scenario in [
      .parentChanged, .wrongDigest, .changedDuringAuthentication, .originalTarget, .occupied,
    ] {
      let fixture = try await CopyFixture(scenario: scenario)
      do {
        try await fixture.copy(fixture.proposal())
        XCTFail("Invalid request was copied: \(scenario)")
      } catch {
        let actions = await fixture.transport.actions
        XCTAssertFalse(actions.contains("RESERVE"))
        XCTAssertFalse(actions.contains("PUT"))
      }
    }
  }

  func testUncertainReplyDoesNotResubmitConfirmedOperation() async throws {
    let fixture = try await CopyFixture(scenario: .lostReply)
    let id = UUID()
    let initial = try fixture.proposal(operationID: id)
    let reopened = try fixture.proposal(operationID: id)
    XCTAssertNotEqual(initial.name, reopened.name)
    XCTAssertEqual(initial.receiptID.storageName, reopened.receiptID.storageName)
    for proposal in [initial, reopened] {
      do {
        try await fixture.copy(proposal)
        XCTFail("A lost reply was reported as a verified copy")
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .reviewRequired)
      }
    }
    let actions = await fixture.transport.actions
    XCTAssertEqual(actions.filter { $0 == "PUT" }.count, 1)
    XCTAssertEqual(actions.filter { $0 == "RESERVE" }.count, 1)
  }

  func testWrongSessionAndCrossVaultAreRejectedAtReview() async throws {
    let fixture = try await CopyFixture()
    XCTAssertThrowsError(try fixture.proposal(epoch: UUID()))
    let anotherProof = try await CopyFixture.root(key: "other", rootID: "another")
    XCTAssertThrowsError(try fixture.proposal(destination: anotherProof))
  }

  func testLongAndExtensionlessNamesFitEncryptedLeafLimit() async throws {
    let fixture = try await CopyFixture()
    let extensionless = String(repeating: "映", count: 47)
    let reviewed = try fixture.proposal(label: extensionless)
    XCTAssertEqual(reviewed.label, extensionless)
    XCTAssertLessThanOrEqual(reviewed.name.utf8.count, 143)
    XCTAssertEqual((reviewed.name as NSString).pathExtension, "")
    let unusual =
      "🧑" + String(repeating: "\u{301}", count: 18) + "." + String(repeating: "a", count: 104)
    let another = try fixture.proposal(label: unusual)
    XCTAssertLessThanOrEqual(another.name.utf8.count, 143)
    XCTAssertEqual((another.name as NSString).pathExtension, String(repeating: "a", count: 104))
  }
}

private struct CopyFixture {
  let account = EncryptedSpaceFixtures.account
  let credential = FileVersionsFixtures.credential
  let source: EncryptedDirectory
  let destination: EncryptedDirectory
  let original: EncryptedVaultDownload
  let target: URL
  let epoch = UUID()
  let transport: CopyTransport
  let ciphertext = Data(
    base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")!

  private final class Scratch {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    init() throws {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
  }

  private let scratch: Scratch
  private let stage: URL
  private let scenario: CopyTransport.Scenario

  static func root(key: String = "vault", rootID: String = "root") async throws
    -> EncryptedDirectory
  {
    let account = EncryptedSpaceFixtures.account
    let url =
      key == "vault"
      ? EncryptedSpaceFixtures.root
      : EncryptedSpaceFixtures.root.deletingLastPathComponent().appendingPathComponent(key)
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([
          EncryptedSpaceFixtures.drive(id: key, rootID: rootID, url: url)
        ]),
        EncryptedSpaceFixtures.response(
          EncryptedSpaceFixtures.xml(href: url.absoluteString, id: rootID)),
      ])
    ).fetch(
      for: EncryptedSpaceFixtures.locator(id: key, rootID: rootID, url: url),
      credential: FileVersionsFixtures.credential)
    return EncryptedDirectory(root: proof)
  }

  init(sameParent: Bool = false, scenario: CopyTransport.Scenario = .accepted) async throws {
    self.scenario = scenario
    let root = try await Self.root()
    let src = root.url.appendingPathComponent(String(repeating: "a", count: 26))
    let dst = root.url.appendingPathComponent(String(repeating: "b", count: 26))
    let parent = CopyTransport.listing(
      root.url, id: "root",
      children: [
        CopyTransport.row(src, id: "from", folder: true),
        CopyTransport.row(dst, id: "to", folder: true),
      ])
    let parents = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([parent])
    ).children(of: root, credential: credential, requireSession: {})
    source = try XCTUnwrap(parents.first?.folder)
    destination = try XCTUnwrap(parents[sameParent ? 0 : 1].folder)
    target = destination.url.appendingPathComponent(String(repeating: "c", count: 26))
    let originalURL = source.url.appendingPathComponent(String(repeating: "d", count: 26))
    let originalRow = CopyTransport.row(originalURL, id: "source", size: ciphertext.count)
    let before = CopyTransport.listing(source.url, id: "from", children: [originalRow])
    let originals = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([before])
    ).children(of: source, credential: credential, sessionEpoch: epoch, requireSession: {})
    original = try XCTUnwrap(originals.first?.onlineTransfer)
    transport = CopyTransport(
      source: source.url, original: originalURL, destination: destination.url, target: target,
      bytes: ciphertext, scenario: scenario)
    scratch = try Scratch()
    stage = scratch.directory.appendingPathComponent("encrypted")
    try ciphertext.write(to: stage)
  }

  func proposal(
    label: String = "Notes.md", operationID: UUID = UUID(), epoch suppliedEpoch: UUID? = nil,
    destination suppliedDestination: EncryptedDirectory? = nil
  ) throws -> EncryptedVaultCopy {
    try EncryptedVaultCopy(
      original: original, label: label, from: source, to: suppliedDestination ?? destination,
      account: account, sessionEpoch: suppliedEpoch ?? epoch, operationID: operationID)
  }

  func copy(_ proposal: EncryptedVaultCopy) async throws {
    let transport = self.transport
    let checkedSource = scenario == .parentChanged ? destination : source
    let encoded = (scenario == .originalTarget ? original.url : target).lastPathComponent
    let digest = Data(SHA256.hash(data: scenario == .wrongDigest ? Data() : ciphertext))
    try await EncryptedVaultCopyClient(
      writer: EncryptedCameraCreateClient(
        account: account, transport: transport, download: transport, upload: transport,
        supportsCreate: { _ in false }),
      sourceListing: EncryptedSpaceDirectoryClient(account: account, transport: transport)
    ).copy(
      proposal, in: destination, ciphertext: stage, credential: credential,
      authenticate: { [original, ciphertext, scenario] file, length in
        guard digest == Data(SHA256.hash(data: try Data(contentsOf: file))),
          length == original.plaintextBytes
        else { throw EncryptedCameraCreateError.invalidStage }
        if scenario == .changedDuringAuthentication {
          var changed = ciphertext
          changed[changed.count - 1] ^= 1
          try changed.write(to: file)
        }
      }, encode: { _ in encoded }, requireSession: {},
      recheckOriginal: {
        await transport.noteRecheck()
        return checkedSource
      },
      reserve: { [destination] receipt in
        guard receipt.canRecover, receipt.pendingOriginal(in: destination)?.encodedName == encoded
        else { throw EncryptedCameraCreateError.reviewRequired }
        try await transport.reserve()
      })
  }
}

private actor CopyTransport: HTTPTransport, FileUploadTransport, FileDownloadTransport {
  enum Scenario {
    case accepted, sourceID, sourceName, sourceSize, sourceVersion, partialSource
    case parentChanged, wrongDigest, changedDuringAuthentication, originalTarget, occupied,
      lostReply
  }

  let source: URL
  let original: URL
  let destination: URL
  let target: URL
  let bytes: Data
  let scenario: Scenario
  private(set) var actions: [String] = []
  private(set) var submitted: URLRequest?
  private(set) var readback: URLRequest?
  private var reserved = false

  init(source: URL, original: URL, destination: URL, target: URL, bytes: Data, scenario: Scenario) {
    self.source = source
    self.original = original
    self.destination = destination
    self.target = target
    self.bytes = bytes
    self.scenario = scenario
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    guard request.httpMethod == "PROPFIND", let url = request.url,
      url == source || url == destination
    else { throw CloudError.invalidResponse }
    actions.append("PROPFIND")
    var rows: [String] = []
    if url == source {
      let name =
        scenario == .sourceName ? String(repeating: "e", count: 26) : original.lastPathComponent
      let id = scenario == .sourceID ? "stale-source" : "source"
      let tag = scenario == .sourceVersion ? "\"stale\"" : "\"source\""
      rows.append(
        Self.row(
          source.appendingPathComponent(name), id: id,
          size: bytes.count + (scenario == .sourceSize ? 1 : 0), tag: tag))
    }
    if url == destination && scenario == .occupied {
      rows.append(
        Self.row(
          destination.appendingPathComponent(target.lastPathComponent.uppercased()),
          id: "already", folder: true))
    }
    if url == destination && submitted != nil && scenario != .lostReply {
      rows.append(Self.row(target, id: "created", size: bytes.count, tag: "\"created\""))
    }
    return Self.listing(
      url, id: url == source ? "from" : "to", children: rows,
      partial: url == source && scenario == .partialSource)
  }

  func upload(
    _ request: URLRequest, from file: URL, maximumResponseBytes: Int
  ) throws -> FileUploadResponse {
    guard reserved, request.url == target, try Data(contentsOf: file) == bytes else {
      throw CloudError.invalidResponse
    }
    actions.append("PUT")
    submitted = request
    if scenario == .lostReply { throw CloudError.network }
    return FileUploadResponse(url: target, status: 201, receivedBytes: 0, etag: "\"created\"")
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    actions.append("GET")
    readback = request
    try await validate(
      FileDownloadMetadata(
        url: target, status: 200,
        headers: ["ETag": "\"created\"", "Content-Length": String(bytes.count)]))
    try await consume(bytes)
  }

  func noteRecheck() { actions.append("RECHECK ORIGINAL") }

  func reserve() throws {
    guard !reserved else { throw EncryptedCameraCreateError.reviewRequired }
    reserved = true
    actions.append("RESERVE")
  }

  static func row(
    _ url: URL, id: String, folder: Bool = false, size: Int = 0, tag: String = "\"source\""
  ) -> String {
    """
    <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype><oc:fileid>\(id)</oc:fileid>
    <d:getcontentlength>\(size)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  static func listing(
    _ parent: URL, id: String, children: [String], partial: Bool = false
  ) -> HTTPResponse {
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
      \(row(parent, id: id, folder: true))\(children.joined())</d:multistatus>
      """
    return HTTPResponse(
      status: 207, body: Data(xml.utf8), url: parent, link: partial ? "<next>" : nil)
  }
}
