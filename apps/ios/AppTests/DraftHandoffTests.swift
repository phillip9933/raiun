#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class DraftHandoffTests: XCTestCase {
    private func package(
      name: String = "Test.raiundraft", parent: URL = UITestFiles.root,
      size: Int64 = 100, etag: String? = "\"version\""
    ) -> CloudItem {
      CloudItem(
        id: "test-package", name: name, url: parent.appendingPathComponent(name),
        isFolder: false, size: size, modifiedAt: nil, etag: etag)
    }

    func testBindingMatchesAndroidAtRootAndPreservesSubdirectoryAndPort() throws {
      let root = try XCTUnwrap(URL(string: "https://CLOUD.example.invalid:443/"))
      let path = try XCTUnwrap(URL(string: "https://cloud.example.invalid:8443/Files%20Here/"))
      XCTAssertEqual(try DraftHandoffBinding.server(root), "https://cloud.example.invalid")
      XCTAssertEqual(
        try DraftHandoffBinding.server(path), "https://cloud.example.invalid:8443/Files%20Here")
      let invalid = try XCTUnwrap(URL(string: "https://cloud.example.invalid/?q=other"))
      XCTAssertThrowsError(try DraftHandoffBinding.server(invalid))
    }

    func testOnlyVersionedDirectChildrenOfPersonalAreAdmitted() {
      let root = UITestFiles.root
      let child = root.appendingPathComponent("Folder")
      let personal = UITestFiles.space
      let project = CloudSpace(
        id: personal.id, name: "Personal", davRoot: root, rootItemID: personal.rootItemID,
        isProject: true)
      XCTAssertTrue(DraftHandoffSelection.accepts(package(), in: personal, folder: root))
      XCTAssertFalse(DraftHandoffSelection.accepts(package(), in: project, folder: root))
      XCTAssertFalse(DraftHandoffSelection.accepts(package(), in: personal, folder: child))
      for item in [
        package(parent: child), package(name: "test.txt"), package(etag: nil),
        package(etag: "W/\"weak\""), package(size: 0),
        package(size: Int64(DraftHandoffCodec.maxBytes) + 1),
      ] {
        XCTAssertFalse(DraftHandoffSelection.accepts(item, in: personal, folder: root))
      }
    }

    func testSavedPackageRequiresAnUnambiguousPersonalOrigin() throws {
      let account = UITestFiles.account
      let personal = UITestFiles.space
      let item = package()
      let snapshot = try XCTUnwrap(
        SavedDraftHandoff.origin(for: item, in: personal, account: account))
      let saved = OfflineRecord(
        accountID: account.id, item: item, spaceID: personal.id, draftHandoffOrigin: snapshot)
      let legacy = OfflineRecord(accountID: account.id, item: item, spaceID: personal.id)
      let replacement = CloudSpace(
        id: personal.id, name: personal.name, davRoot: personal.davRoot,
        rootItemID: "other-root", isPersonal: true)

      func resolve(
        _ record: OfflineRecord, _ discovery: AppStore.SpaceDiscovery, _ space: CloudSpace? = nil
      ) throws -> NewTextDraftOrigin? {
        let harness = try AppLockHostedHarness(self)
        harness.store.adoptUITest(
          account: account, space: space, items: [], sampleMode: false, discovery: discovery)
        XCTAssertEqual(harness.store.selectedAccount, account)
        return SavedDraftHandoff.origin(for: record, in: harness.store)
      }

      XCTAssertEqual(try resolve(saved, .notChecked), snapshot)
      XCTAssertEqual(try resolve(saved, .failed("Offline")), snapshot)
      XCTAssertNil(try resolve(saved, .loaded))
      XCTAssertNil(try resolve(saved, .failed("Sign in", needsSignIn: true), personal))
      XCTAssertNil(try resolve(saved, .loaded, replacement))
      XCTAssertNil(try resolve(legacy, .notChecked))
      XCTAssertEqual(try resolve(legacy, .loaded, personal), snapshot)
    }

    func testDisconnectedImportCreatesIndependentDraftsAndLeavesSavedPackageIntact() async throws {
      let harness = try AppLockHostedHarness(self)
      let account = UITestFiles.account
      let personal = UITestFiles.space
      harness.store.adoptUITest(
        account: account, space: nil, items: [], sampleMode: false, discovery: .failed("Offline"))
      harness.library.admit(account.id)
      let body = "# Test draft"
      let sealed = try DraftHandoffCodec.seal(
        serverURL: DraftHandoffBinding.server(account.server), driveID: personal.id,
        name: "Test.md", text: body)
      let item = package(size: Int64(sealed.bytes.count))
      let origin = try XCTUnwrap(
        SavedDraftHandoff.origin(for: item, in: personal, account: account))
      let record = OfflineRecord(
        accountID: account.id, item: item, spaceID: personal.id, draftHandoffOrigin: origin)
      let root = harness.root.appendingPathComponent("files", isDirectory: true)
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true))
      let staged = try catalog.stagingURL(for: record)
      try sealed.bytes.write(to: staged)
      let original = try catalog.commit(record, downloadedFile: staged)
      harness.library.selectAccount(account.id)
      let saved = try XCTUnwrap(harness.library.offline.first)
      let selection = try XCTUnwrap(
        SavedDraftHandoff(record: saved, scene: harness.scene, store: harness.store))

      let first = try await harness.store.receiveSavedDraftHandoff(selection, code: sealed.code)
      let second = try await harness.store.receiveSavedDraftHandoff(selection, code: sealed.code)
      let draft = try XCTUnwrap(first.saved)
      XCTAssertEqual(draft.body, Data(body.utf8))
      XCTAssertEqual(draft.summary.kind, .markdown)
      XCTAssertNotEqual(draft.summary.id, try XCTUnwrap(second.saved).summary.id)
      XCTAssertNil(harness.store.draftUploadDestination(first))
      XCTAssertEqual(try harness.store.localTextDrafts(selection.access).drafts.count, 2)
      XCTAssertEqual(try Data(contentsOf: original), sealed.bytes)

      try catalog.remove(saved)
      do {
        _ = try await harness.store.receiveSavedDraftHandoff(selection, code: sealed.code)
        XCTFail("A stale listing authorized another import after removal")
      } catch is OfflineCatalogError {}
      XCTAssertEqual(try harness.store.localTextDrafts(selection.access).drafts.count, 2)
    }

    func testSceneRevocationInvalidatesReceiverEvenAfterReturn() throws {
      let harness = try AppLockHostedHarness(self)
      let item = package()
      harness.store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [item], sampleMode: false)
      let selection = try XCTUnwrap(
        DraftHandoffSelection(item: item, scene: harness.scene, store: harness.store))
      XCTAssertTrue(selection.isCurrent(in: harness.store))
      harness.access.sceneChanged(harness.scene, to: .inactive, at: 1)
      harness.access.sceneChanged(harness.scene, to: .active, at: 2)
      XCTAssertFalse(selection.isCurrent(in: harness.store))
      XCTAssertNil(DraftHandoffSelection(item: item, scene: nil, store: harness.store))
    }

    func testOutgoingReviewRejectsStaleRevisionAndSceneBeforeSubmission() async throws {
      let harness = try AppLockHostedHarness(self)
      let item = package()
      harness.store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [item], sampleMode: false)
      let selection = try XCTUnwrap(
        DraftHandoffSelection(item: item, scene: harness.scene, store: harness.store))
      let reservation = UUID()
      let review = try EditorDraftHandoff(
        personal: UITestFiles.space, source: selection.destination, reservation: reservation,
        name: "Pending.md", text: "Unsaved edits",
        current: { selection.isCurrent(in: $0) },
        requireRevision: { _ in throw TextDraftError.changed })
      XCTAssertTrue(review.isCurrent(in: harness.store))
      do {
        _ = try await review.send(in: harness.store)
        XCTFail("Stale revision admitted")
      } catch TextDraftError.changed {}
      XCTAssertNil(harness.store.activeDraftUploads[reservation])
      harness.access.sceneChanged(harness.scene, to: .inactive, at: 1)
      harness.access.sceneChanged(harness.scene, to: .active, at: 2)
      XCTAssertFalse(review.isCurrent(in: harness.store))
    }

    func testCancelledReceiveStopsBeforeResolvingTheAccount() async throws {
      let harness = try AppLockHostedHarness(self)
      let item = package()
      harness.store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [item], sampleMode: false)
      let selection = try XCTUnwrap(
        DraftHandoffSelection(item: item, scene: harness.scene, store: harness.store))
      let task = Task { @MainActor in
        _ = try await harness.store.receiveDraftHandoff(
          selection, code: String(repeating: "a", count: 32))
      }
      task.cancel()
      do {
        try await task.value
        XCTFail("A cancelled receive created a draft")
      } catch is CancellationError {
        XCTAssertTrue(selection.isCurrent(in: harness.store))
      }
    }

    func testImportedNamePreservesKindWithoutReusingAnExistingTarget() throws {
      XCTAssertEqual(try ReceivedDraftName("Note.ocnote").kind, .openCloudNote)
      XCTAssertEqual(try ReceivedDraftName("Readme.MARKDOWN").kind, .markdown)
      XCTAssertEqual(try ReceivedDraftName("Text.txt").kind, .plainText)
      XCTAssertNotEqual(try ReceivedDraftName("Review.md").base, "Review")
      XCTAssertThrowsError(try ReceivedDraftName("archive.zip"))
      for name in ["multi.part.md", "test:copy.txt", String(repeating: "a", count: 250) + ".txt"] {
        let base = try ReceivedDraftName(name).base
        XCTAssertTrue(base.hasPrefix("Raiun-"))
        XCTAssertNotNil(UUID(uuidString: String(base.dropFirst(6))))
      }
    }

    func testHandoffResultDescriptionsDoNotIncludeTheCodeOrFilename() {
      let code = DraftHandoffCode(filename: "file.raiundraft", code: "synthetic")
      XCTAssertEqual(String(describing: code), "DraftHandoffCode")
      XCTAssertEqual(String(reflecting: code), "DraftHandoffCode")
    }
  }
#endif
