import CryptoKit
import Foundation
import Synchronization
import XCTest

@testable import RaiunCore

final class EncryptedCameraCreateTests: XCTestCase {
  func testPhotosWriteUsesUniqueNameAndBindsCiphertextToItsOriginal() async throws {
    for scenario: CameraCreateTransport.Scenario in [.accepted, .changedSource, .lostReply] {
      let fixture = try await Fixture(scenario)
      let start = Date(timeIntervalSince1970: 100)
      let setup = try EncryptedCameraBackupPlan.Setup(
        photosAfter: start, account: fixture.account,
        destination: fixture.directory, proof: Data([1]))
      let row = PhotoBackupSchedulePage.Asset(
        cursor: try PhotoBackupPageCursor(identifier: "camera"),
        metadata: PhotoBackupAsset(
          identifier: "camera", media: .photo,
          created: start.addingTimeInterval(1),
          resources: [
            PhotoBackupResource(kind: .photo, filename: "Photo.jpg", typeIdentifier: "public.jpeg")
          ]))
      let page = try EncryptedPhotoPage(
        rows: [row], access: .full, setup: setup,
        account: fixture.account, destination: fixture.directory, proof: Data([1]),
        observedAt: start.addingTimeInterval(2))
      let item = try XCTUnwrap(page.items.first)
      let selected = try item.admit(byteCount: fixture.selection.file.size)
      let stage = try await EncryptedCameraCiphertextStage(
        file: fixture.stage.ciphertext.url, selection: selected)
      XCTAssertFalse(stage.isBound(to: fixture.selection))
      let client = EncryptedCameraCreateClient(
        account: fixture.account, transport: fixture.transport,
        download: fixture.transport, upload: fixture.transport, supportsCreate: { _ in false })
      let transport = fixture.transport
      let attempts = scenario == .lostReply ? 2 : 1
      for _ in 0..<attempts {
        do {
          try await client.createUnique(
            selected, name: EncryptedCameraUniqueName(file: selected.file),
            in: fixture.directory, stage: stage, credential: fixture.credential,
            encode: { await transport.encode($0) },
            requireSession: { try await transport.requireSession() },
            requireOriginal: { try await transport.requireOriginal() },
            reserve: { try transport.reserve($0) })
          XCTAssertEqual(scenario, .accepted)
        } catch {
          XCTAssertNotEqual(scenario, .accepted)
        }
      }
      let requests = await transport.requestMethods
      let put = await transport.put
      switch scenario {
      case .accepted:
        XCTAssertEqual(requests, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET"])
        XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
      case .changedSource:
        XCTAssertEqual(requests, ["PROPFIND"])
      case .lostReply:
        XCTAssertEqual(requests.filter { $0 == "PUT" }.count, 1)
      default: XCTFail("Unexpected scenario")
      }
    }
  }

  func testReviewedCreateSubmitsOneEncryptedObjectAndVerifiesExactReadback() async throws {
    let fixture = try await Fixture()
    try await fixture.run()
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests, ["PROPFIND", "PUT", "PROPFIND", "GET"])
    let put = await fixture.transport.put
    XCTAssertEqual(put?.url, fixture.target)
    XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(put?.value(forHTTPHeaderField: "If-Match"))
    let get = await fixture.transport.get
    XCTAssertEqual(get?.value(forHTTPHeaderField: "If-Match"), "\"created\"")
  }

  func testUnsupportedDestinationDoesNotReadOrWrite() async throws {
    let fixture = try await Fixture()
    let production = EncryptedCameraCreateClient(account: EncryptedSpaceFixtures.account)
    XCTAssertFalse(production.canCreate(in: fixture.directory))
    do {
      try await fixture.run(supported: false)
      XCTFail("Expected fail-closed capability check")
    } catch let error as EncryptedCameraCreateError {
      XCTAssertEqual(error, .unsupportedDestination)
    }
    let requests = await fixture.transport.requestMethods
    XCTAssertTrue(requests.isEmpty)
  }

  func testOccupiedAliasAndChangedSourceNeverSubmit() async throws {
    for scenario: CameraCreateTransport.Scenario in [.occupied, .changedSource, .partialListing] {
      let fixture = try await Fixture(scenario)
      do {
        try await fixture.run()
        XCTFail("Refused camera upload went through")
      } catch {
        let requests = await fixture.transport.requestMethods
        XCTAssertEqual(requests, ["PROPFIND"])
      }
    }
  }

  func testPrivateStageChangedAfterHashNeverSubmits() async throws {
    let fixture = try await Fixture()
    var changed = fixture.ciphertext
    changed[changed.count - 1] ^= 1
    try changed.write(to: fixture.stage.ciphertext.url)
    do {
      try await fixture.run()
      XCTFail("Changed stage went through")
    } catch {
      let requests = await fixture.transport.requestMethods
      XCTAssertEqual(requests, ["PROPFIND"])
    }
  }

  func testFailedCommitVerificationNeverRetriesWrites() async throws {
    for scenario: CameraCreateTransport.Scenario in [.lostReply, .incorrectReadback, .revoked] {
      let fixture = try await Fixture(scenario)
      do {
        try await fixture.run()
        XCTFail("Uncertain upload was reported as verified")
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .reviewRequired)
      }
      let requests = await fixture.transport.requestMethods
      XCTAssertEqual(requests.filter { $0 == "PUT" }.count, 1)
      if scenario != .incorrectReadback { XCTAssertFalse(requests.contains("GET")) }
    }
  }

  func testPreflightInterruptionDoesNotReserveAnUnsentCameraFile() async throws {
    let fixture = try await Fixture(.interruptedBeforeStart)
    do {
      try await fixture.runUnique()
      XCTFail("Preflight interruption must stop the upload")
    } catch {
      let requests = await fixture.transport.requestMethods
      let receipt = await fixture.transport.receipt
      XCTAssertEqual(requests, ["PROPFIND"])
      XCTAssertNil(receipt)
    }
  }

  func testUniqueNameReservesBeforeOneCreateAndDoesNotProbeTheLeaf() async throws {
    let fixture = try await Fixture()
    try await fixture.runUnique()
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET"])
    let encodedInput = await fixture.transport.encodedInput
    XCTAssertEqual(encodedInput, "Photo-4f879423-a982-4473-9364-42ce4189204f.jpg")
    let put = await fixture.transport.put
    XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
  }

  func testUniqueRunWithUncertainCommitCannotWriteAgainWithSameReservation() async throws {
    let fixture = try await Fixture(.lostReply)
    for _ in 0..<2 {
      do {
        try await fixture.runUnique()
        XCTFail("Uncertain write appeared successful")
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .reviewRequired)
      }
    }
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests.filter { $0 == "PUT" }.count, 1)
    XCTAssertEqual(requests.filter { $0 == "RESERVE" }.count, 1)
  }

  func testInterruptedCreateReadsBackTheReservedObjectWithoutAnotherPut() async throws {
    let fixture = try await Fixture(.lostReplyCommitted)
    do {
      try await fixture.runUnique()
      XCTFail("Expected interrupted upload")
    } catch let error as EncryptedCameraCreateError {
      XCTAssertEqual(error, .reviewRequired)
    }
    let saved = await fixture.transport.receipt
    let receipt = try XCTUnwrap(saved)
    XCTAssertTrue(receipt.canRecover)
    let id = EncryptedCameraUploadID(digest: Data(repeating: 13, count: 32))
    let key = SymmetricKey(data: Data(repeating: 11, count: 32))
    let sealed = try id.seal(receipt, accountID: fixture.account.id, key: key)
    let reopened = try id.open(sealed, accountID: fixture.account.id, key: key)
    try FileManager.default.removeItem(at: fixture.stage.ciphertext.url)
    try await fixture.recover(reopened)
    let methods = await fixture.transport.requestMethods
    XCTAssertEqual(methods, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET", "PROPFIND"])
    let request = await fixture.transport.get
    XCTAssertEqual(request?.url, fixture.target)
    XCTAssertEqual(request?.value(forHTTPHeaderField: "If-Match"), "\"created\"")
  }

  func testRecoveryRefusesMissingDamagedChangedAndRevokedObjects() async throws {
    for scenario: CameraCreateTransport.Scenario in [
      .lostReply, .incorrectReadback, .changedAfterReadback, .revoked,
    ] {
      let fixture = try await Fixture(scenario)
      do {
        try await fixture.runUnique()
        // Only recovery checks that the same version is still visible after readback.
        XCTAssertEqual(scenario, .changedAfterReadback)
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .reviewRequired)
      }
      let saved = await fixture.transport.receipt
      do {
        try await fixture.recover(XCTUnwrap(saved))
        XCTFail("An unverified upload was reported as recovered")
      } catch {
        let methods = await fixture.transport.requestMethods
        XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
        XCTAssertEqual(methods.filter { $0 == "RESERVE" }.count, 1)
        if scenario == .lostReply || scenario == .revoked {
          XCTAssertFalse(methods.contains("GET"))
        }
      }
    }
  }

  func testLegacyAndOtherDestinationReceiptsNeverAuthorizeReadbackOrReplay() async throws {
    let fixture = try await Fixture()
    let legacy = EncryptedCameraUploadReceipt(nonce: UUID())
    let otherDestination = EncryptedCameraUploadReceipt(
      nonce: UUID(),
      recovery: .init(
        directoryDigest: Data(repeating: 42, count: 32),
        encodedName: fixture.target.lastPathComponent, size: fixture.stage.ciphertext.size,
        ciphertextDigest: fixture.stage.ciphertext.digest))
    XCTAssertFalse(legacy.canRecover)
    XCTAssertTrue(otherDestination.canRecover)
    for receipt in [legacy, otherDestination] {
      do {
        try await fixture.recover(receipt)
        XCTFail("Receipt lacks evidence for readback in this destination")
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .reviewRequired)
      }
    }
    let methods = await fixture.transport.requestMethods
    XCTAssertTrue(methods.isEmpty)
  }

  func testReceiptEnvelopeBindsSignInAndSourceWithoutStoringLabel() throws {
    let id = EncryptedCameraUploadID(digest: Data(repeating: 13, count: 32))
    let other = EncryptedCameraUploadID(digest: Data(repeating: 14, count: 32))
    let key = SymmetricKey(data: Data(repeating: 0x5a, count: 32))
    let receipt = EncryptedCameraUploadReceipt(nonce: UUID())
    let sealed = try id.seal(receipt, accountID: "a", key: key)
    XCTAssertEqual(try id.open(sealed, accountID: "a", key: key), receipt)
    XCTAssertThrowsError(try other.open(sealed, accountID: "a", key: key))
    XCTAssertThrowsError(try id.open(sealed, accountID: "b", key: key))
    XCTAssertFalse(id.storageName.contains("Photo"))
  }
}

final class EncryptedVaultDraftSiblingTests: XCTestCase {
  func testOneConditionalCreateVerifiesSiblingAndNeverWritesOriginal() async throws {
    let fixture = try await Fixture()
    let approval = try await fixture.sibling()
    XCTAssertTrue(approval.name.hasPrefix("Draft-"))
    XCTAssertTrue(approval.name.hasSuffix(".MARKDOWN"))
    try await fixture.createSibling(approval)
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET"])
    let put = await fixture.transport.put
    XCTAssertEqual(put?.url, fixture.target)
    XCTAssertNotEqual(put?.url, fixture.originalURL)
    XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
  }

  func testMissingSourceAndOriginalTargetAreRefusedBeforeReservation() async throws {
    for originalAsTarget in [false, true] {
      let fixture = try await Fixture()
      let approval = try await fixture.sibling(includeOriginal: originalAsTarget)
      do {
        try await fixture.createSibling(approval, originalAsTarget: originalAsTarget)
        XCTFail("The source or destination check was bypassed")
      } catch {
        let requests = await fixture.transport.requestMethods
        XCTAssertEqual(requests, originalAsTarget ? [] : ["PROPFIND"])
      }
    }
  }

  func testAmbiguousCopyUsesSameReservationAcrossNewNameProposals() async throws {
    let fixture = try await Fixture(.lostReply)
    let originalApproval = try await fixture.sibling()
    let reopenedApproval = try await fixture.sibling(revision: originalApproval.draftRevision)
    XCTAssertNotEqual(originalApproval.name, reopenedApproval.name)
    XCTAssertEqual(originalApproval.receiptID.storageName, reopenedApproval.receiptID.storageName)
    for approval in [originalApproval, reopenedApproval] {
      do {
        try await fixture.createSibling(approval)
        XCTFail("Unverified copy was reported as saved")
      } catch let error as EncryptedCameraCreateError {
        XCTAssertEqual(error, .reviewRequired)
      }
    }
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests.filter { $0 == "PUT" }.count, 1)
    XCTAssertEqual(requests.filter { $0 == "RESERVE" }.count, 1)
  }
}

final class EncryptedVaultScanCreateTests: XCTestCase {
  func testConfirmedScanStreamsToReviewedNameAndVerifiesCiphertext() async throws {
    let fixture = try await Fixture()
    let proposal = try fixture.scan()
    XCTAssertEqual(proposal.label, "Contract.pdf")
    XCTAssertTrue(proposal.name.hasPrefix("Contract-"))
    XCTAssertTrue(proposal.name.hasSuffix(".pdf"))
    try await fixture.createScan(proposal)
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET"])
    let encodedInput = await fixture.transport.encodedInput
    XCTAssertEqual(encodedInput, proposal.name)
    let put = await fixture.transport.put
    XCTAssertEqual(put?.url, fixture.target)
    XCTAssertEqual(put?.value(forHTTPHeaderField: "If-None-Match"), "*")
  }

  func testCameraInterruptionBeforeSubmissionDoesNotReserveScan() async throws {
    let fixture = try await Fixture(.interruptedBeforeStart)
    do {
      try await fixture.createScan(fixture.scan())
      XCTFail("Interrupted scan appeared saved")
    } catch {
      let requests = await fixture.transport.requestMethods
      let receipt = await fixture.transport.receipt
      XCTAssertEqual(requests, ["PROPFIND"])
      XCTAssertNil(receipt)
    }
  }

  func testInterruptedScanCanVerifyExactCiphertextWithoutResending() async throws {
    let fixture = try await Fixture(.lostReplyCommitted)
    let proposal = try fixture.scan()
    do {
      try await fixture.createScan(proposal)
      XCTFail("Interrupted scan appeared saved")
    } catch let error as EncryptedCameraCreateError {
      XCTAssertEqual(error, .reviewRequired)
    }
    let saved = await fixture.transport.receipt
    let receipt = try XCTUnwrap(saved)
    XCTAssertEqual(receipt.nonce, proposal.nonce)
    XCTAssertTrue(receipt.canRecover)
    let key = SymmetricKey(data: Data(repeating: 42, count: 32))
    let sealed = try proposal.receiptID.seal(receipt, accountID: fixture.account.id, key: key)
    let reopened = try proposal.receiptID.open(sealed, accountID: fixture.account.id, key: key)
    try await fixture.recover(reopened)
    let requests = await fixture.transport.requestMethods
    XCTAssertEqual(requests, ["PROPFIND", "RESERVE", "PUT", "PROPFIND", "GET", "PROPFIND"])
  }

  func testOccupiedUncertainAndRevokedScansAreNotRepeated() async throws {
    for scenario: CameraCreateTransport.Scenario in [.occupied, .lostReply, .changedSource] {
      let fixture = try await Fixture(scenario)
      let id = UUID()
      let first = try fixture.scan(captureID: id)
      let second = try fixture.scan(captureID: id)
      XCTAssertNotEqual(first.name, second.name)
      XCTAssertEqual(first.receiptID.storageName, second.receiptID.storageName)
      for review in [first, second] {
        do {
          try await fixture.createScan(review)
          XCTFail("The unchecked scan was reported as saved")
        } catch {
          continue
        }
      }
      let requests = await fixture.transport.requestMethods
      let writes = scenario == .lostReply ? 1 : 0
      XCTAssertEqual(requests.filter { $0 == "PUT" }.count, writes)
      XCTAssertEqual(requests.filter { $0 == "RESERVE" }.count, writes)
      if scenario == .changedSource { XCTAssertTrue(requests.isEmpty) }
    }
  }
}

private struct Fixture {
  let account = EncryptedSpaceFixtures.account
  let credential = FileVersionsFixtures.credential
  let directory: EncryptedDirectory
  let selection: EncryptedCameraSelection
  let target: URL
  var originalURL: URL {
    target.deletingLastPathComponent().appendingPathComponent(String(repeating: "c", count: 26))
  }
  let stage: EncryptedCameraCiphertextStage
  let transport: CameraCreateTransport
  let ciphertext = Data(
    base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ==")!

  private final class Scratch {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    init() throws {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
  }
  private let scratch: Scratch

  init(_ scenario: CameraCreateTransport.Scenario = .accepted) async throws {
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: credential)
    let root = EncryptedDirectory(root: proof)
    let parent = EncryptedSpaceFixtures.root.appendingPathComponent(
      String(repeating: "a", count: 26))
    let branch = CameraCreateTransport.listing(
      at: EncryptedSpaceFixtures.root,
      children: [
        CameraCreateTransport.row(parent, id: "parent", isFolder: true)
      ], id: "root")
    let children = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([branch])
    ).children(of: root, credential: credential, requireSession: {})
    directory = try XCTUnwrap(children.first?.folder)
    target = parent.appendingPathComponent(String(repeating: "b", count: 26))
    let start = Date(timeIntervalSince1970: 100)
    let reviewed = try EncryptedCameraBackupPlan.Selection(
      activationID: UUID(), activatedAt: start, sourceID: UUID(), account: account,
      destination: directory)
    let file = EncryptedCameraBackupPlan.File(
      id: "photo", path: ["Photo.jpg"], media: .photo,
      size: try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: Int64(ciphertext.count)),
      modified: start.addingTimeInterval(1), locallyAvailable: true)
    let process = UUID()
    let first = try EncryptedCameraBackupPlan.Scan(
      selection: reviewed, processEpoch: process, elapsedMilliseconds: 1_000,
      observedAt: start.addingTimeInterval(2), files: [file])
    let second = try EncryptedCameraBackupPlan.Scan(
      selection: reviewed, processEpoch: process, elapsedMilliseconds: 11_000,
      observedAt: start.addingTimeInterval(12), files: [file])
    selection = try EncryptedCameraBackupPlan.ReviewPages(
      previous: first, current: second, selection: reviewed
    ).confirm(file.id, on: 0, checking: second)
    scratch = try Scratch()
    let path = scratch.url.appendingPathComponent("encrypted")
    try ciphertext.write(to: path)
    stage = try await EncryptedCameraCiphertextStage(file: path, selection: selection)
    transport = CameraCreateTransport(
      parent: parent, target: target, bytes: ciphertext, scenario: scenario)
  }

  func run(supported: Bool = true) async throws {
    let checked = directory
    let transport = self.transport
    try await EncryptedCameraCreateClient(
      account: account, transport: transport, download: transport, upload: transport,
      supportsCreate: { candidate in supported && candidate.sameVaultLocation(as: checked) }
    ).create(
      selection, in: directory, encodedName: target.lastPathComponent, stage: stage,
      credential: credential, requireSession: { try await transport.requireSession() },
      requireOriginal: { try await transport.requireOriginal() })
  }

  func runUnique() async throws {
    let transport = self.transport
    let nonce = try XCTUnwrap(UUID(uuidString: "4f879423-a982-4473-9364-42ce4189204f"))
    let name = try EncryptedCameraUniqueName(file: selection.file, nonce: nonce)
    XCTAssertEqual(name.label, "Photo.jpg")
    try await EncryptedCameraCreateClient(
      account: account, transport: transport, download: transport, upload: transport,
      supportsCreate: { _ in false }
    ).createUnique(
      selection, name: name, in: directory, stage: stage, credential: credential,
      encode: { await transport.encode($0) },
      requireSession: { try await transport.requireSession() },
      requireOriginal: { try await transport.requireOriginal() },
      reserve: { try transport.reserve($0) })
  }

  func recover(_ receipt: EncryptedCameraUploadReceipt) async throws {
    let transport = self.transport
    try await EncryptedCameraCreateClient(
      account: account, transport: transport, download: transport, upload: transport,
      supportsCreate: { _ in false }
    ).recoverUnique(
      receipt, in: directory, credential: credential,
      requireSession: { try await transport.requireSession() })
  }

  func sibling(revision: UUID = UUID(), includeOriginal: Bool = true) async throws
    -> EncryptedVaultDraftSibling
  {
    let parent = target.deletingLastPathComponent()
    let row = CameraCreateTransport.row(
      originalURL, id: "original", isFolder: false, size: ciphertext.count)
    let listing = CameraCreateTransport.listing(at: parent, children: [row], id: "parent")
    let epoch = UUID()
    let children = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([listing])
    ).children(of: directory, credential: credential, sessionEpoch: epoch, requireSession: {})
    let file = try XCTUnwrap(children.first?.file)
    if includeOriginal { await transport.setOriginal(row) }
    return try EncryptedVaultDraftSibling(
      original: file, label: "Draft.MARKDOWN", in: directory, account: account,
      draftRevision: revision, sessionEpoch: epoch)
  }

  func createSibling(_ approval: EncryptedVaultDraftSibling, originalAsTarget: Bool = false)
    async throws
  {
    let transport = self.transport
    let encoded = (originalAsTarget ? originalURL : target).lastPathComponent
    let payload = try EncryptedVaultDraftEnvelope.ciphertext(
      ciphertext, expectedPlaintextBytes: Int(selection.file.size))
    try await EncryptedVaultDraftCreateClient(
      writer: EncryptedCameraCreateClient(
        account: account, transport: transport, download: transport, upload: transport,
        supportsCreate: { _ in false }
      )
    ).create(
      approval, in: directory, ciphertext: payload, file: stage.ciphertext.url,
      credential: credential,
      encode: { _ in encoded }, requireSession: { try await transport.requireSession() },
      requireDraft: { try await transport.requireOriginal() },
      reserve: { try transport.reserve() })
  }

  func scan(captureID: UUID = UUID()) throws -> EncryptedVaultScanProposal {
    try EncryptedVaultScanProposal(
      label: "Contract.pdf", captureID: captureID, directory: directory, account: account)
  }

  func createScan(_ proposal: EncryptedVaultScanProposal) async throws {
    let transport = self.transport
    try await EncryptedVaultScanCreateClient(
      writer: EncryptedCameraCreateClient(
        account: account, transport: transport, download: transport, upload: transport,
        supportsCreate: { _ in false }
      )
    ).create(
      proposal, in: directory, ciphertext: stage.ciphertext.url,
      plaintextBytes: Int(selection.file.size), credential: credential,
      encode: { await transport.encode($0) },
      requireSession: {
        try await transport.requireSession()
        try await transport.requireOriginal()
      }, reserve: { try transport.reserve($0) })
  }
}

private actor CameraCreateTransport: HTTPTransport, FileUploadTransport, FileDownloadTransport {
  enum Scenario {
    case accepted, changedSource, occupied, partialListing, lostReply, incorrectReadback, revoked
    case lostReplyCommitted, changedAfterReadback, interruptedBeforeStart
  }
  let parent: URL
  let target: URL
  let bytes: Data
  let scenario: Scenario
  private struct Trace {
    var requests: [String] = []
    var receipt: EncryptedCameraUploadReceipt?
    var reserved = false
  }

  private let trace = Mutex(Trace())
  var requestMethods: [String] { trace.withLock { $0.requests } }
  private(set) var put: URLRequest?
  private(set) var get: URLRequest?
  private(set) var encodedInput: String?
  var receipt: EncryptedCameraUploadReceipt? { trace.withLock { $0.receipt } }
  private var original: String?

  init(parent: URL, target: URL, bytes: Data, scenario: Scenario) {
    self.parent = parent
    self.target = target
    self.bytes = bytes
    self.scenario = scenario
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    guard request.httpMethod == "PROPFIND", request.url == parent else {
      throw CloudError.invalidResponse
    }
    trace.withLock { $0.requests.append("PROPFIND") }
    let children: [String]
    if scenario == .occupied {
      let alias = parent.appendingPathComponent(target.lastPathComponent.uppercased())
      children = [Self.row(alias, id: "already", isFolder: true)]
    } else if put != nil && scenario != .lostReply {
      let replaced =
        scenario == .changedAfterReadback && requestMethods.filter { $0 == "GET" }.count == 2
      let id = replaced ? "replacement" : "created"
      children = [Self.row(target, id: id, isFolder: false, size: bytes.count)]
    } else {
      children = []
    }
    return Self.listing(
      at: parent, children: (original.map { [$0] } ?? []) + children, id: "parent",
      partial: scenario == .partialListing)
  }

  func upload(
    _ request: URLRequest, from source: URL, maximumResponseBytes: Int,
    start: FileUploadStart?, progress: @escaping @Sendable (FileUploadProgress) async -> Void
  ) async throws -> FileUploadResponse {
    if scenario == .interruptedBeforeStart { throw CancellationError() }
    try await start?()
    return try upload(request, from: source, maximumResponseBytes: maximumResponseBytes)
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int) throws
    -> FileUploadResponse
  {
    trace.withLock { $0.requests.append("PUT") }
    put = request
    guard try Data(contentsOf: source) == bytes else { throw FileUploadError.sourceChanged }
    if scenario == .lostReply || scenario == .lostReplyCommitted { throw CloudError.network }
    return FileUploadResponse(url: target, status: 201, receivedBytes: 0, etag: "\"created\"")
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    trace.withLock { $0.requests.append("GET") }
    get = request
    try await validate(
      FileDownloadMetadata(
        url: target, status: 200,
        headers: ["ETag": "\"created\"", "Content-Length": String(bytes.count)]))
    var contents = bytes
    if scenario == .incorrectReadback { contents[contents.count - 1] ^= 1 }
    try await consume(contents.prefix(11))
    try await consume(contents.dropFirst(11))
  }

  func requireSession() throws {
    if scenario == .revoked && put != nil { throw CancellationError() }
  }

  func requireOriginal() throws {
    if scenario == .changedSource { throw FolderBackupSourceError.sourceChanged }
  }

  func encode(_ name: String) -> String {
    encodedInput = name
    return target.lastPathComponent
  }

  nonisolated func reserve(_ receipt: EncryptedCameraUploadReceipt? = nil) throws {
    try trace.withLock { log in
      guard !log.reserved else { throw EncryptedCameraCreateError.reviewRequired }
      log.reserved = true
      log.receipt = receipt
      log.requests.append("RESERVE")
    }
  }

  func setOriginal(_ row: String) { original = row }

  static func row(_ url: URL, id: String, isFolder: Bool, size: Int = 0) -> String {
    """
    <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
    <d:resourcetype>\(isFolder ? "<d:collection/>" : "")</d:resourcetype><oc:fileid>\(id)</oc:fileid>
    <d:getcontentlength>\(size)</d:getcontentlength><d:getetag>"created"</d:getetag>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  static func listing(at parent: URL, children: [String], id: String, partial: Bool = false)
    -> HTTPResponse
  {
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
      \(row(parent, id: id, isFolder: true))\(children.joined())</d:multistatus>
      """
    return HTTPResponse(
      status: 207, body: Data(xml.utf8), url: parent, link: partial ? "<next>" : nil)
  }
}
