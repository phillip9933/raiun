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
