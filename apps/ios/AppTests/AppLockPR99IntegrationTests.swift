#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class AppLockPR99IntegrationTests: XCTestCase {
    func testNewSheetTargetsDoNotReviveAcrossLockOrAccountReplacement() throws {
      let store = AppStore()
      let account = UITestFiles.account
      let space = UITestFiles.space
      let item = CloudItem(
        id: "plain-file", name: "Memo.txt",
        url: UITestFiles.root.appendingPathComponent("Memo.txt"),
        isFolder: false, size: 2, modifiedAt: nil, etag: "\"v1\"")
      store.adoptUITest(account: account, space: space, items: [item], sampleMode: false)
      let session = try XCTUnwrap(store.searchContext())
      let versions = try XCTUnwrap(store.fileVersionsContext(for: item))
      let trash = try XCTUnwrap(store.trashContext())
      let notifications = try XCTUnwrap(store.notificationsContext())
      let scan = try XCTUnwrap(store.folderDestination())
      let action = FileActionsTarget(
        session: session, space: space, folder: store.folder, item: item)
      XCTAssertTrue(action.isCurrent(in: store))
      XCTAssertTrue(store.folderDestinationIsCurrent(scan))
      XCTAssertTrue(store.fileVersionsContextIsCurrent(versions))
      XCTAssertTrue(store.trashContextIsCurrent(trash))
      XCTAssertTrue(store.notificationsContextIsCurrent(notifications))
      store.appLock.lock()
      XCTAssertFalse(store.contentIsReady)
      XCTAssertFalse(action.isCurrent(in: store))
      XCTAssertFalse(store.folderDestinationIsCurrent(scan))
      XCTAssertThrowsError(try store.setAccountAccent(.jade, for: account))
      XCTAssertTrue(store.accountAccents.isEmpty)
      XCTAssertThrowsError(try store.fileVersionsServices(context: versions))
      XCTAssertThrowsError(try store.trashServices(context: trash))
      XCTAssertThrowsError(
        try store.notificationsServices(context: notifications, sceneIsActive: { true }))
      let preparation = try store.appLock.beginHostedPreparation()
      _ = try store.appLock.commitHostedPreparation(preparation)
      store.adoptUITest(account: account, space: space, items: [item], sampleMode: false)
      XCTAssertTrue(store.contentIsReady)
      XCTAssertNotNil(store.fileVersionsContext(for: item))
      XCTAssertNotNil(store.folderDestination())
      XCTAssertFalse(action.isCurrent(in: store))
      XCTAssertFalse(store.folderDestinationIsCurrent(scan))
      XCTAssertFalse(store.fileVersionsContextIsCurrent(versions))
      XCTAssertFalse(store.trashContextIsCurrent(trash))
      XCTAssertFalse(store.notificationsContextIsCurrent(notifications))
      let fresh = try XCTUnwrap(store.fileVersionsContext(for: item))
      let other = SavedAccount(
        id: UUID().uuidString, server: account.server,
        username: "other-synthetic", displayName: "Other synthetic")
      store.adoptUITest(account: other, space: space, items: [item], sampleMode: false)
      XCTAssertFalse(store.fileVersionsContextIsCurrent(fresh))
      store.adoptUITest(account: account, space: space, items: [item], sampleMode: false)
      XCTAssertFalse(store.fileVersionsContextIsCurrent(fresh))
    }

    func testGeneratedUploadsRefuseWhileSealedBeforeCredentialsOrHistory() async throws {
      let (root, library, access, backend) = try self.library()
      let account = UITestFiles.account
      library.admit(account.id)
      access.lock()
      let drain = library.sealForAppLock()
      await drain.wait()
      var acknowledged = false
      let id = library.upload(
        generated: Data("ok".utf8), maximumBytes: 2, contentType: "text/plain",
        name: "Memo.txt", destination: UITestFiles.root.appendingPathComponent("Memo.txt"),
        space: UITestFiles.space, account: account,
        credential: {
          XCTFail("A sealed generated upload acquired credentials")
          return .bearer("synthetic")
        }, acknowledged: { acknowledged = true })
      XCTAssertNil(id)
      let calls = await backend.calls()
      XCTAssertEqual(calls, 0)
      XCTAssertFalse(acknowledged)
      XCTAssertTrue(library.transfers.isEmpty)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testQueuedGeneratedUploadDrainsBeforeReadmissionWithoutCredentialOrAcknowledgement()
      async throws
    {
      let (_, library, access, backend) = try self.library()
      let account = UITestFiles.account
      library.admit(account.id)
      var acknowledged = false
      let id = library.upload(
        generated: Data("ok".utf8), maximumBytes: 2, contentType: "text/plain",
        name: "Memo.txt", destination: UITestFiles.root.appendingPathComponent("Memo.txt"),
        space: UITestFiles.space, account: account,
        credential: {
          XCTFail("The retired generated upload acquired credentials")
          return .bearer("synthetic")
        }, acknowledged: { acknowledged = true })
      XCTAssertNotNil(id)
      // No suspension occurs between registration and revocation.
      access.lock()
      let drain = library.sealForAppLock()
      await drain.wait()
      let calls = await backend.calls()
      XCTAssertEqual(calls, 0)
      XCTAssertFalse(acknowledged)
      XCTAssertTrue(library.transfers.isEmpty)
      let preparation = try access.beginHostedPreparation()
      try library.prepareForAppLock(accounts: [account], preparation: preparation)
      let admission = try access.commitHostedPreparation(preparation)
      try library.publishForAppLock(admission: admission)
      XCTAssertEqual(library.transfers.map(\.status), [.cancelled])
    }

    private func library() throws -> (URL, FileLibrary, AppLockController, PR99SealedUpload) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let access = AppLockController.hostedReadyDisabled()
      let backend = PR99SealedUpload()
      return (
        root,
        FileLibrary(
          access: access, storageRoot: root,
          uploader: FileUploader(transport: backend, preflight: backend)),
        access, backend
      )
    }
  }

  private actor PR99SealedUpload: FileUploadTransport, HTTPTransport {
    private var count = 0
    func calls() -> Int { count }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      count += 1
      throw CloudError.network
    }
    func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int) throws
      -> FileUploadResponse
    {
      count += 1
      throw CloudError.network
    }
  }
#endif
