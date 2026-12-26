#if RAIUN_VAULT_LINKED
  import Foundation
  import XCTest

  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class VaultCameraBackupReviewTests: XCTestCase {
    func testSavedRunCannotOutliveSessionOrUseReplacedApproval() async throws {
      let (account, proof, _, _, folder) = try await vaultFixture()
      let root = EncryptedDirectory(root: proof)
      let route = [root, folder]
      let saved = try EncryptedCameraBackupPlan.Setup(
        photosAfter: Date(), account: account, destination: folder, proof: proof.opaqueProof)
      let enabled = try saved.scheduling(on: route, proof: proof.opaqueProof)
      let replacement = try saved.scheduling(on: route, proof: proof.opaqueProof)
      var automation = VaultCameraAutomation()
      let consent = try XCTUnwrap(enabled.schedule?.consentID)
      let run = try XCTUnwrap(automation.start(consent))
      XCTAssertNil(automation.start(consent))
      XCTAssertFalse(automation.admits(enabled, active: true, protected: true))
      XCTAssertThrowsError(try automation.bind(route, run: UUID()))
      try automation.bind(route, run: run)
      XCTAssertTrue(automation.admits(enabled, active: true, protected: true))
      XCTAssertFalse(automation.admits(enabled, active: false, protected: true))
      XCTAssertFalse(automation.admits(enabled, active: true, protected: false))
      XCTAssertFalse(automation.admits(replacement, active: true, protected: true))
      XCTAssertFalse(automation.admits(saved, active: true, protected: true))
      automation.end(run, status: .paused)
      XCTAssertTrue(automation.route.isEmpty)
      XCTAssertNil(automation.start(consent))
      automation.update(.uploading, run: run)
      XCTAssertEqual(automation.status, .paused)
    }

    func testStaleFilesSourceWithdrawsReviewAndPreservesSavedSetup() async throws {
      let initial = try await checkingReview()
      for error: any Error in [
        FolderBackupSourceError.sourceChanged, FolderBackupSourceError.stale,
        EncryptedCameraBackupPlan.Failure.changedSource,
      ] {
        var review = initial
        review.comparisonFailed(error)
        XCTAssertNil(review.selection)
        XCTAssertNil(review.sourceID)
        XCTAssertTrue(review.sources.isEmpty)
        XCTAssertEqual(review.saved, initial.saved)
        guard case .failed = review.result else { return XCTFail("Expected a failed review") }
      }
    }

    func testTransientComparisonFailureAllowsRetryWithSameSetup() async throws {
      let initial = try await checkingReview()
      for error: any Error in [
        FolderBackupSourceError.incompleteInventory, FolderBackupSourceError.permission,
        CloudError.network,
      ] {
        var review = initial
        review.comparisonFailed(error)
        XCTAssertEqual(review.selection?.activationID, initial.selection?.activationID)
        XCTAssertEqual(review.sourceID, initial.sourceID)
        XCTAssertEqual(review.sources.map(\.id), initial.sources.map(\.id))
        XCTAssertEqual(review.saved, initial.saved)
        guard case .failed = review.result else { return XCTFail("Expected a failed review") }
      }
    }

    func testAutomaticConsentIsBoundToThisVisibleReview() async throws {
      var review = try await checkingReview()
      XCTAssertFalse(review.beginWatching())
      review.result = .idle
      XCTAssertNil(review.watchID)
      let previous = review.id
      XCTAssertTrue(review.beginWatching())
      XCTAssertNotEqual(review.id, previous)
      let token = try XCTUnwrap(review.watchID)
      XCTAssertTrue(review.busy)
      XCTAssertFalse(review.beginWatching())
      review.result = .uploading("Original.jpg")
      review.uploadedCount = 3
      XCTAssertFalse(review.endWatching(UUID()))
      XCTAssertEqual(review.watchID, token)
      XCTAssertTrue(review.endWatching(token))
      XCTAssertNil(review.watchID)
      guard case .backupStopped(3) = review.result else { return XCTFail("Expected stop") }
      XCTAssertTrue(review.beginWatching())
      XCTAssertFalse(review.endWatching(token))
      XCTAssertNotNil(review.watchID)
    }

    func testManualPhotosPageCommitsOnlyAfterLoadAndDoesNotMoveSavedCursor() async throws {
      let (account, proof, _, _, folder) = try await vaultFixture()
      let cutoff = Date(timeIntervalSince1970: 1_000)
      let setup = try EncryptedCameraBackupPlan.Setup(
        photosAfter: cutoff, account: account, destination: folder, proof: proof.opaqueProof)
      let a = try PhotoBackupPageCursor(identifier: "asset-a")
      let b = try PhotoBackupPageCursor(identifier: "asset-b")
      func page(_ cursor: PhotoBackupPageCursor, more: Bool) throws -> EncryptedPhotoPage {
        try EncryptedPhotoPage(
          rows: [.init(cursor: cursor, metadata: nil)], access: .full, setup: setup,
          account: account, destination: folder, proof: proof.opaqueProof,
          observedAt: cutoff.addingTimeInterval(1), moreAssets: more)
      }
      var browsing = EncryptedSpaceBrowser.VaultCameraBackupReview.PhotoBrowsing()
      browsing.loaded(try XCTUnwrap(browsing.requested(.first)), page: try page(a, more: true))
      let next = try XCTUnwrap(browsing.requested(.next))
      XCTAssertEqual(next, [nil, a])
      // A failed read of the next page leaves both the retry target and current page intact.
      XCTAssertFalse(browsing.hasPrevious)
      XCTAssertEqual(browsing.cursors, [nil])
      XCTAssertEqual(browsing.requested(.next), next)
      browsing.loaded(next, page: try page(b, more: false))
      XCTAssertFalse(browsing.hasNext)
      XCTAssertTrue(browsing.hasPrevious)
      XCTAssertEqual(browsing.requested(.previous), [nil])
      XCTAssertEqual(browsing.requested(.first), [nil])
      XCTAssertNil(setup.photoCursor)
    }

    func testStopKeepsReceiptAndVerifiedCountForThePossibleWrite() async throws {
      var review = try await checkingReview()
      review.result = .idle
      XCTAssertTrue(review.beginWatching())
      let token = try XCTUnwrap(review.watchID)
      review.result = .uploading("Original.jpg")
      review.uploadedCount = 2
      let receipt = UUID()
      review.submission = .unverified(receipt)
      XCTAssertTrue(review.endWatching(token))
      guard case .backupStopped(2) = review.result else { return XCTFail("Expected stop") }
      XCTAssertTrue(review.submission.needsVerification)
      XCTAssertEqual(review.submission.receipt, receipt)
    }

    func testScanKeepsCaptureOnlyForFailuresBeforeReservation() {
      typealias Status = EncryptedSpaceBrowser.VaultScanState.Status
      let unsent = Status.failed(ScanEncodingError.outputTooLarge, reservationExists: false)
      XCTAssertEqual(unsent, .failed(.limit))
      XCTAssertTrue(unsent.canReviewCapture)
      XCTAssertFalse(unsent.dropsCapture)
      let stopped = Status.stopped(reserved: false)
      XCTAssertEqual(stopped, .failed(.stopped))
      XCTAssertTrue(stopped.canReviewCapture)
      for status in [
        Status.failed(ScanEncodingError.encoding, reservationExists: true),
        Status.failed(ScanEncodingError.encoding, reservationExists: nil),
        Status.stopped(reserved: true),
      ] {
        XCTAssertEqual(status, .reviewRequired)
        XCTAssertFalse(status.canReviewCapture)
        XCTAssertTrue(status.dropsCapture)
      }
    }

    func testRecoveryRouteDoesNotAllowUploadOrAcceptUnrelatedScan() {
      let scan = UUID()
      guard let file = URL(string: "file:///test") else { return XCTFail("Invalid test URL") }
      for mode in [VaultTransferReview.Mode.cameraRecovery(nil), .scanRecovery(scan)] {
        XCTAssertTrue(mode.permits(.reload))
        XCTAssertTrue(mode.permits(.verify(scan)))
        XCTAssertFalse(mode.permits(.prepare(file)))
        XCTAssertFalse(mode.permits(.send(scan)))
        XCTAssertFalse(mode.permits(.discard(scan)))
      }
      XCTAssertFalse(VaultTransferReview.Mode.scanRecovery(scan).permits(.verify(UUID())))
    }

    func testAutomaticConsentRequiresTheSelectedSavedSource() async throws {
      var review = try await checkingReview()
      review.result = .idle
      review.sourceID = UUID()
      XCTAssertFalse(review.beginWatching())
      review.sourceID = review.saved?.sourceID
      review.selection = nil
      XCTAssertFalse(review.beginWatching())
      XCTAssertNil(review.watchID)
    }

    func testVaultFolderReviewLocksExactLabelAndDestination() async throws {
      let (_, proof, epoch, entries, child) = try await vaultFixture()
      let parent = EncryptedDirectory(root: proof)
      var newFolder = VaultLocationChange(
        kind: .newFolder, original: "", entry: nil,
        sourceRoute: [parent], path: "/")
      let longName = String(repeating: "a", count: 160)
      newFolder.edit(longName)
      newFolder.prepare(in: parent, epoch: epoch)
      XCTAssertEqual(newFolder.label, longName)
      XCTAssertTrue(newFolder.invalidName)
      XCTAssertNil(newFolder.review)
      newFolder.edit("Family photos")
      newFolder.prepare(in: parent, epoch: epoch)
      let confirmed = try XCTUnwrap(newFolder.review)
      XCTAssertTrue(confirmed.name.hasPrefix("Family photos-"))
      XCTAssertTrue(confirmed.accepts(parent))
      XCTAssertFalse(confirmed.accepts(child))
      newFolder.edit("Other")
      newFolder.prepare(in: parent, epoch: epoch)
      XCTAssertEqual(newFolder.label, "Family photos")
      XCTAssertEqual(newFolder.review?.id, confirmed.id)
      let entry = try XCTUnwrap(entries.first)
      var rename = VaultLocationChange(
        kind: .rename, original: "Photos", entry: entry,
        sourceRoute: [parent], path: "/")
      rename.edit("Family")
      rename.prepare(in: parent, epoch: UUID())
      XCTAssertTrue(rename.invalidDestination)
      XCTAssertNil(rename.review)
      rename.prepare(in: parent, epoch: epoch)
      XCTAssertTrue(try XCTUnwrap(rename.review).name.hasPrefix("Family-"))
      var move = VaultLocationChange(
        kind: .move, original: "Photos", entry: entry,
        sourceRoute: [parent], path: "/")
      XCTAssertFalse(move.permits(child))
      XCTAssertFalse(move.canReview(in: parent))
      move.prepare(in: child, epoch: epoch)
      XCTAssertNil(move.review)
    }

    func testPreparedFileReopensOnlyForItsVaultAndReservationsSurviveCleanup() async throws {
      let (_, proof, _, _, child) = try await vaultFixture()
      let root = EncryptedDirectory(root: proof)
      let slot = try EncryptedCameraUploadID.preparedImport(in: child, proof: proof.opaqueProof)
      let otherSlot = try EncryptedCameraUploadID.preparedImport(in: root, proof: proof.opaqueProof)
      let replaced = try EncryptedCameraUploadID.preparedImport(in: child, proof: Data([2]))
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      let package = directory.appendingPathComponent("pending")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: directory) }
      try FileManager.default.createDirectory(
        at: package, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      try Data(repeating: 1, count: 58).write(to: package.appendingPathComponent("content"))
      let account = UUID().uuidString
      let storage = OfflineVaultFileStore(library: directory, accountID: account)
      defer { XCTAssertNoThrow(try storage.removeAccount()) }
      let receipt = EncryptedCameraUploadReceipt(
        nonce: UUID(),
        recovery: .init(
          directoryDigest: EncryptedCameraUploadReceipt.Recovery.fingerprint(child),
          encodedName: String(repeating: "a", count: 26), size: 58,
          ciphertextDigest: Data(repeating: 1, count: 32)))
      try storage.keepPreparedImport(receipt, package: package, slot: slot)
      let reopened = OfflineVaultFileStore(library: directory, accountID: account)
      let other = OfflineVaultFileStore(library: directory, accountID: UUID().uuidString)
      XCTAssertNil(try other.preparedImport(slot))
      XCTAssertNil(try reopened.preparedImport(otherSlot))
      XCTAssertNil(try reopened.preparedImport(replaced))
      let stage = try XCTUnwrap(try reopened.preparedImport(slot))
      XCTAssertEqual(stage.receipt, receipt)
      XCTAssertFalse(try reopened.hasCameraUpload(stage.key))
      try reopened.reserveCameraUpload(receipt, id: stage.key)
      try reopened.ensureUploadIndexed(receipt, id: stage.key)
      try reopened.ensureUploadIndexed(receipt, id: stage.key)
      let pending = try await reopened.pendingCameraUploads(in: child) {}
      XCTAssertFalse(pending.incomplete)
      XCTAssertEqual(pending.items.map(\.receipt), [receipt])
      let wrong = try await reopened.pendingCameraUploads(in: root) {}
      XCTAssertTrue(wrong.items.isEmpty)
      // An unrelated unreadable reservation remains occupied but must not
      // hide the other interrupted uploads.
      let damaged = EncryptedCameraUploadID.submittedImport(UUID())
      try reopened.reserveCameraUpload(receipt, id: damaged)
      try reopened.ensureUploadIndexed(receipt, id: damaged)
      let brokenFile = stage.file.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(damaged.storageName)
      try Data([0]).write(to: brokenFile)
      let partial = try await reopened.pendingCameraUploads(in: child) {}
      XCTAssertTrue(partial.incomplete)
      XCTAssertEqual(partial.items.map(\.key.pendingKey), [stage.key.pendingKey])
      XCTAssertThrowsError(try reopened.reserveCameraUpload(receipt, id: damaged))
      try reopened.removePreparedImport(stage)
      XCTAssertNil(try reopened.preparedImport(slot))
      XCTAssertThrowsError(try reopened.reserveCameraUpload(receipt, id: stage.key))
      try reopened.confirmIndexedCameraUpload(receipt, id: stage.key)
      let verified = try await reopened.pendingCameraUploads(in: child) {}
      XCTAssertTrue(verified.items.isEmpty)
      XCTAssertTrue(try XCTUnwrap(reopened.cameraUpload(stage.key)).verified)
      XCTAssertThrowsError(try reopened.reserveCameraUpload(receipt, id: stage.key))
    }

    private func vaultFixture() async throws -> (
      CloudAccount, EncryptedSpaceRootProof, UUID, [EncryptedDirectoryEntry], EncryptedDirectory
    ) {
      let server = try XCTUnwrap(URL(string: "https://camera.invalid"))
      let account = CloudAccount(id: "fixture", server: server, displayName: "Example")
      let root = server.appendingPathComponent("dav/spaces/encrypted")
      let folder = root.appendingPathComponent("9cmn80lns8obm4t3koceogil20")
      let marker =
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
      let drive = """
        {"value":[{"id":"vault","name":"Test","root":{"id":"root","webDavUrl":"\(root.absoluteString)"},
        "@libre.graph.contentType":"application/vnd.opencloud.vault"}]}
        """
      func row(_ url: URL, id: String, properties: String = "") -> String {
        """
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
        <d:resourcetype><d:collection/></d:resourcetype><oc:fileid>\(id)</oc:fileid>\(properties)
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
      }
      func listing(_ rows: String) -> HTTPResponse {
        let body = """
          <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
          \(rows)</d:multistatus>
          """
        return HTTPResponse(status: 207, body: Data(body.utf8))
      }
      let transport = CameraTransport([
        HTTPResponse(status: 200, body: Data(drive.utf8)),
        listing(row(root, id: "root", properties: "<v:integrity-id>\(marker)</v:integrity-id>")),
        listing(
          row(root, id: "root")
            + row(folder, id: "folder", properties: "<d:getetag>&quot;folder-v1&quot;</d:getetag>")),
      ])
      let locator = EncryptedSpaceLocator(
        accountID: account.id, server: server, id: "vault",
        name: "Test", rootItemID: "root", advertisedRoot: root)
      let credential = AccessCredential.bearer("synthetic")
      let proof = try await EncryptedSpaceRootProofClient(account: account, transport: transport)
        .fetch(for: locator, credential: credential)
      let epoch = UUID()
      let children = try await EncryptedSpaceDirectoryClient(account: account, transport: transport)
        .children(
          of: EncryptedDirectory(root: proof), credential: credential, sessionEpoch: epoch,
          requireSession: {})
      let destination = try XCTUnwrap(children.first?.folder)
      return (account, proof, epoch, children, destination)
    }

    private func checkingReview() async throws -> EncryptedSpaceBrowser.VaultCameraBackupReview {
      let (account, proof, _, _, destination) = try await vaultFixture()
      let server = account.server
      let bookmark = try JSONSerialization.data(withJSONObject: [
        "version": 1, "accountID": account.id, "server": server.absoluteString, "bookmark": "AQ==",
      ])
      let source = try JSONDecoder().decode(FolderBackupSource.self, from: bookmark)
      let picked = try EncryptedCameraBackupPlan.PickedFolder(folder: source, name: "Test photos")
      let sourceID = UUID()
      let grant = try source.cameraGrant(sourceID: sourceID, account: account)
      let setup = try EncryptedCameraBackupPlan.Setup(
        grant: grant, folderDigest: Data(repeating: 1, count: 32),
        activatedAt: Date(timeIntervalSince1970: 1_000), account: account,
        destination: destination, proof: proof.opaqueProof, picked: picked)
      let selection = try setup.selection(
        profileRevision: nil, grant: grant, account: account,
        destination: destination, proof: proof.opaqueProof)
      return EncryptedSpaceBrowser.VaultCameraBackupReview(
        sources: [.init(id: sourceID, picked: picked)], profileRevision: nil,
        saved: setup, selection: selection, sourceID: sourceID, result: .checking)
    }
  }

  private actor CameraTransport: HTTPTransport {
    private var replies: [HTTPResponse]

    init(_ replies: [HTTPResponse]) { self.replies = replies }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      guard !replies.isEmpty else { throw CancellationError() }
      return replies.removeFirst()
    }
  }
#endif
