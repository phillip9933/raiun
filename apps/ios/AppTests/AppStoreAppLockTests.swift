#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AppStoreAppLockTests: XCTestCase {
    func testSharedRestorationStartsOnceAndCallerCancellationDoesNotCancelBootstrap() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      let request = Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        return h.store.startRestorationIfNeeded()
      }
      let owned = await request.value
      await owned.value
      await h.store.startRestorationIfNeeded().value
      XCTAssertTrue(h.store.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
      h.access.lock()
      await h.store.startRestorationIfNeeded().value
      XCTAssertFalse(h.store.contentIsReady)
      XCTAssertEqual(h.content.reads, 1)
    }

    func testProductionStoreStartsSealedAndDirectEffectsRefuseBeforeCredentialsOrNetwork()
      async throws
    {
      let store = AppStore()
      XCTAssertFalse(store.contentIsReady)
      XCTAssertNil(store.searchContext())
      XCTAssertNil(store.recentContext())
      let connected = await store.connect(
        server: "https://example.invalid", username: "test", password: "test")
      XCTAssertFalse(connected)
      XCTAssertThrowsError(try store.appLock.captureAdmission())
      do {
        _ = try await store.network {
          XCTFail("Sealed network must not start")
          return 1
        }
        XCTFail("Expected refusal")
      } catch {}
      XCTAssertTrue(store.accounts.isEmpty)
    }

    func testPreviouslyCancelledRequestStillJoinsBeforeReadmissionAndCannotPublish() async throws {
      let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
      await h.store.restore()
      let started = expectation(description: "Registered request started")
      let held = AppLockHeldOperation(started)
      var published = false
      let operation = Task { @MainActor in
        do {
          _ = try await h.store.network {
            await held.wait()
            return 7
          }
          published = true
        } catch {}
      }
      let began = await XCTWaiter().fulfillment(of: [started], timeout: 3)
      XCTAssertEqual(began, .completed)
      // This cancels the request through the earlier navigation path, not the lock path.
      await h.store.selectAccount(UITestFiles.account)
      h.access.lock()
      let waiting = expectation(description: "Readmission started joining the cancelled request")
      var signalled = false
      let observer = h.access.objectWillChange.sink {
        if h.access.phase == .draining && !signalled {
          signalled = true
          waiting.fulfill()
        }
      }
      let readmission = Task {
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        await h.activate(at: ProcessInfo.processInfo.systemUptime + 10)
      }
      let draining = await XCTWaiter().fulfillment(of: [waiting], timeout: 3)
      XCTAssertEqual(draining, .completed)
      XCTAssertEqual(h.content.reads, 1)
      XCTAssertFalse(h.access.contentIsReady)
      held.release()
      await operation.value
      await readmission.value
      XCTAssertFalse(published)
      XCTAssertEqual(h.content.reads, 2)
      XCTAssertTrue(h.access.contentIsReady)
      withExtendedLifetime(observer) {}
    }

    func testFolderAncestorRequiresCurrentGenerationAndActiveScene() async throws {
      let h = try AppLockHostedHarness(self)
      let store = h.store
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items)
      let documents = try XCTUnwrap(UITestFiles.items.first(where: { $0.id == "documents" }))
      await store.openFolder(documents)
      let generation = store.contextGeneration
      let revision = try XCTUnwrap(h.access.ownerSceneRevision(h.scene))

      await store.jumpToFolderAncestor(
        at: 0, generation: UUID(), scene: h.scene, sceneRevision: revision
      ) { XCTFail("A stale folder action must not clear or change the browser") }
      await store.jumpToFolderAncestor(
        at: 0, generation: generation, scene: h.scene, sceneRevision: UUID()
      ) { XCTFail("An action from a stale scene must not clear or change the browser") }
      XCTAssertEqual(store.folder, documents.url)

      var accepted = false
      await store.jumpToFolderAncestor(
        at: 0, generation: generation, scene: h.scene, sceneRevision: revision
      ) { accepted = true }
      XCTAssertTrue(accepted)
      XCTAssertEqual(store.folder, UITestFiles.root)
      XCTAssertEqual(store.breadcrumbs.map(\.name), ["Personal"])

      await store.openFolder(documents)
      let secondGeneration = store.contextGeneration
      h.access.lock()
      await store.jumpToFolderAncestor(
        at: 0, generation: secondGeneration, scene: h.scene, sceneRevision: revision
      ) { XCTFail("A locked browser must not accept folder navigation") }
      XCTAssertTrue(store.breadcrumbs.isEmpty)
    }

    func testFolderSignInRecoveryKeepsLoadedSpacesAndFollowsTheSelectedScope() async throws {
      let h = try AppLockHostedHarness(self)
      let store = h.store
      var account = UITestFiles.account
      let identityProvider = URL(string: "https://identity.example.test")!
      account.oauth = OAuthSessionBinding(
        accountID: account.id, server: account.server, issuer: identityProvider.absoluteString,
        clientID: "test", authorizationEndpoint: identityProvider.appendingPathComponent("auth"),
        tokenEndpoint: identityProvider.appendingPathComponent("token"),
        verifiedServerUserID: "test-owner")
      store.adoptUITest(account: account, space: UITestFiles.space, items: UITestFiles.items)
      store.recordFolderReadFailure(OAuthSessionError.busy, for: account)
      XCTAssertNil(store.folderSignInFailure)
      store.recordFolderReadFailure(CancellationError(), for: account)
      XCTAssertNil(store.folderSignInFailure)
      store.recordFolderReadFailure(OAuthSessionError.invalidArchive, for: UITestFiles.account)
      XCTAssertNil(store.folderSignInFailure)

      store.recordFolderReadFailure(OAuthSessionError.invalidArchive, for: account)
      XCTAssertEqual(
        store.folderSignInFailure, OAuthSessionError.invalidArchive.localizedDescription)
      XCTAssertEqual(store.selectedAccount, account)
      XCTAssertEqual(store.spaces, [UITestFiles.space])
      XCTAssertEqual(store.items, UITestFiles.items)
      guard case .loaded = store.spaceDiscovery else { return XCTFail("Spaces must stay loaded") }

      store.showSpaceLocations()
      XCTAssertNil(store.folderSignInFailure)
      XCTAssertEqual(store.spaces, [UITestFiles.space])
      await store.selectSpace(UITestFiles.space)
      store.recordFolderReadFailure(OAuthSessionError.invalidArchive, for: account)
      XCTAssertNotNil(store.folderSignInFailure)
      h.access.lock()
      XCTAssertNil(store.folderSignInFailure)
    }

    func testProjectSpaceCreationFromFolderRequiresTheOriginalLocationAndOwner() throws {
      let harness = try AppLockHostedHarness(self)
      let store = harness.store
      let space = UITestFiles.space
      store.adoptUITest(account: UITestFiles.account, space: space, items: [], sampleMode: false)

      let fromFolder = try XCTUnwrap(store.projectSpaceCreationAccess(in: harness.scene))
      XCTAssertEqual(fromFolder.originFolder?.folder, space.davRoot)
      XCTAssertTrue(store.projectSpaceCreationIsCurrent(fromFolder))

      store.showSpaceLocations()
      XCTAssertFalse(store.projectSpaceRefreshIsCurrent(fromFolder))
      let fromSpaces = try XCTUnwrap(store.projectSpaceCreationAccess(in: harness.scene))
      XCTAssertNil(fromSpaces.originFolder)
      XCTAssertTrue(store.projectSpaceCreationIsCurrent(fromSpaces))

      store.appLock.sceneChanged(
        harness.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
      XCTAssertFalse(store.projectSpaceRefreshIsCurrent(fromSpaces))
      XCTAssertNil(store.projectSpaceCreationAccess(in: harness.scene))
    }

    func testOldPickerDestinationAndContextStayInvalidAfterSameAccountReadmission() async throws {
      let h = try AppLockHostedHarness(self)
      let account = UITestFiles.account
      let space = UITestFiles.space
      let store = h.store
      store.adoptUITest(account: account, space: space, items: UITestFiles.items, sampleMode: false)
      let context = try XCTUnwrap(store.searchContext())
      let folder = try XCTUnwrap(store.folder)
      let breadcrumb = try XCTUnwrap(store.breadcrumbs.last)
      XCTAssertEqual(folder, space.davRoot)
      XCTAssertEqual(breadcrumb.url, folder)
      XCTAssertEqual(breadcrumb.itemID, space.rootItemID)
      let destination = UploadDestination(
        account: account, space: space, folder: folder,
        folderItemID: breadcrumb.itemID, generation: store.contextGeneration)

      let unownedRoot = h.root.appendingPathComponent("picker-fixture", isDirectory: true)
        .resolvingSymlinksInPath().standardizedFileURL
      let sourceDirectory = unownedRoot.appendingPathComponent("tmp", isDirectory: true)
      try FileManager.default.createDirectory(
        at: sourceDirectory, withIntermediateDirectories: true)
      let source = sourceDirectory.appendingPathComponent("unowned-picker-source.txt")
      let contents = Data("private fixture bytes".utf8)
      try contents.write(to: source)
      let unownedPicker = UploadPickerCopies(testContainer: unownedRoot)
      let copy = try unownedPicker.accept(url: source, accountID: account.id)
      let receipt = unownedRoot.appendingPathComponent(
        "Library/Application Support/Raiun/PickerCopies/\(copy.accountID)/"
          + copy.id.uuidString.lowercased() + ".json")
      let receiptBytes = try Data(contentsOf: receipt)
      let files = h.root.appendingPathComponent("files", isDirectory: true)

      store.appLock.lock()
      let preparation = try store.appLock.beginHostedPreparation()
      _ = try store.appLock.commitHostedPreparation(preparation)
      store.adoptUITest(account: account, space: space, items: UITestFiles.items, sampleMode: false)
      XCTAssertFalse(store.searchContextIsCurrent(context))
      XCTAssertNotEqual(store.contextGeneration, destination.generation)
      XCTAssertNotNil(store.appLock.activeSceneRevision(h.scene))
      let transferIDs = store.library.transfers.map(\.id)
      let originalStorage = try FileManager.default.contentsOfDirectory(atPath: files.path).sorted()

      do {
        _ = try await store.reviewPickerUpload(
          copy, name: "sample.txt", destination: destination, ownerScene: h.scene)
        XCTFail("A stale destination produced a picker upload review")
      } catch UploadAdmissionError.destinationChanged {
        // Rejected at the service's admission boundary, before source validation.
      } catch {
        XCTFail("Expected destinationChanged, got \(error)")
      }

      XCTAssertEqual(store.library.transfers.map(\.id), transferIDs)
      XCTAssertTrue(transferIDs.isEmpty)
      XCTAssertEqual(try Data(contentsOf: source), contents)
      XCTAssertEqual(try Data(contentsOf: receipt), receiptBytes)
      XCTAssertEqual(
        try FileManager.default.contentsOfDirectory(atPath: files.path).sorted(), originalStorage)
      try unownedPicker.requireUnchanged(copy, accountID: account.id)
      try unownedPicker.release(copy)
    }

    func testRemovalReceiptsRequireSuccessfulDeletionAndFullJournalCommit() throws {
      enum Failure: Error { case controlled }
      let pending = Data(
        "{\"version\":1,\"accounts\":[],\"pendingRemovalIDs\":[\"removed\"]}".utf8)
      for failure in ["none", "delete", "save"] {
        var bytes = pending
        var deleted: [String] = []
        var returned: AccountReadReceipt?
        do {
          returned = try AccountStorage.testReadWithRemovalReceipt(
            load: { bytes },
            save: {
              if failure == "save" { throw Failure.controlled }
              bytes = $0
            },
            delete: {
              if failure == "delete" { throw Failure.controlled }
              deleted.append($0)
            })
        } catch {
          XCTAssertNotEqual(failure, "none")
        }
        if failure == "none" {
          XCTAssertEqual(returned?.completedRemovalIDs, ["removed"])
          XCTAssertEqual(deleted, ["removed"])
          XCTAssertNotEqual(bytes, pending)
        } else {
          XCTAssertNil(returned)
          XCTAssertEqual(bytes, pending)
        }
      }
      let absent = try AccountStorage.testReadWithRemovalReceipt(
        load: { nil }, save: { _ in XCTFail("Absence must not write") },
        delete: { _ in XCTFail("Absence is not removal proof") })
      XCTAssertTrue(absent.accounts.isEmpty)
      XCTAssertTrue(absent.completedRemovalIDs.isEmpty)
    }

    func testSynchronousPublicationObserverCannotRepopulateClosedOrLaterContent() async throws {
      for libraryObserver in [false, true] {
        let h = try AppLockHostedHarness(self, accounts: [UITestFiles.account])
        var sealed = false
        let publisher = libraryObserver ? h.library.objectWillChange : h.store.objectWillChange
        let observer = publisher.sink {
          if h.access.phase == .ready && !sealed {
            sealed = true
            h.access.lock()
          }
        }
        await h.store.restore()
        XCTAssertTrue(sealed)
        XCTAssertFalse(h.store.contentIsReady)
        XCTAssertTrue(h.store.accounts.isEmpty)
        XCTAssertNil(h.store.selectedAccount)
        XCTAssertTrue(h.store.items.isEmpty)
        XCTAssertThrowsError(try h.access.captureAdmission())
        let changed = SavedAccount(
          id: UITestFiles.account.id, server: UITestFiles.server, username: "fixture",
          displayName: "Freshly restored account")
        h.content.accounts = [changed]
        h.access.sceneChanged(h.scene, to: .inactive, at: ProcessInfo.processInfo.systemUptime)
        await h.activate(at: ProcessInfo.processInfo.systemUptime + 10)
        XCTAssertTrue(h.store.contentIsReady)
        XCTAssertEqual(h.store.accounts, [changed])
        XCTAssertNil(h.store.selectedAccount)
        withExtendedLifetime(observer) {}
      }
    }
  }
#endif
