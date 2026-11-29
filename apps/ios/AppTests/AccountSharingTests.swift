#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AccountSharingTests: XCTestCase {
    func testMissingAccountCannotOfferSharing() {
      XCTAssertNil(AppStore().sharingContext(for: target))
    }

    func testSampleInspectionDeniesBeforeCredentialOrRequestEffectsAndPreservesFiles() async throws
    {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      let originalItems = store.items
      let originalFolder = store.folder
      let originalAccount = store.selectedAccount
      let originalSpace = store.selectedSpace
      do {
        _ = try await store.inspectSharing(context: context)
        XCTFail("Sample data cannot inspect authenticated sharing metadata.")
      } catch {
        // A sample-specific error proves the branch before credential lookup was
        // taken; the synthetic account has no persisted credential or HTTP seam.
        guard let error = error as? AccountSharingError, case .sampleAccount = error else {
          XCTFail("Expected the sample-account refusal before external effects.")
          return
        }
      }
      XCTAssertTrue(store.sharingContextIsCurrent(context))
      XCTAssertEqual(store.items, originalItems)
      XCTAssertEqual(store.folder, originalFolder)
      XCTAssertEqual(store.selectedAccount, originalAccount)
      XCTAssertEqual(store.selectedSpace, originalSpace)
      XCTAssertTrue(store.library.transfers.isEmpty)
      XCTAssertTrue(store.library.offline.isEmpty)
      XCTAssertNil(store.message)
    }

    func testAccountChangeRejectsCapturedSharingBeforeSampleOrCredentialBranches() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      let other = SavedAccount(
        id: "22222222-2222-4222-8222-222222222222",
        server: URL(string: "https://other.example.invalid")!, username: "other",
        displayName: "Other")
      let otherSpace = CloudSpace(
        id: "other", name: "Other",
        davRoot: other.server.appendingPathComponent("dav/spaces/other"),
        rootItemID: "other-root")
      store.adoptUITest(account: other, space: otherSpace, items: [], sampleMode: true)
      XCTAssertFalse(store.sharingContextIsCurrent(context))
      await assertUnavailable(store, context: context)
      XCTAssertEqual(store.selectedAccount, other)
      XCTAssertTrue(store.items.isEmpty)
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    func testNavigationRejectsCapturedSharingWithoutRestoringDepartedFolder() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      await store.goBack()
      XCTAssertFalse(store.sharingContextIsCurrent(context))
      await assertUnavailable(store, context: context)
      XCTAssertNil(store.selectedSpace)
      XCTAssertNil(store.folder)
      XCTAssertTrue(store.items.isEmpty)
    }

    func testUnknownAndEncryptedTargetsCannotOfferOrInspectSharing() async throws {
      let store = fixture()
      let unknown = CloudItem(
        id: "not-in-this-folder", name: "Unknown.txt",
        url: UITestFiles.root.appendingPathComponent("Unknown.txt"),
        isFolder: false, size: 10, modifiedAt: nil, etag: "\"synthetic\"")
      XCTAssertNil(store.sharingContext(for: unknown))
      let session = try XCTUnwrap(store.searchContext())
      await assertUnavailable(
        store,
        context: ItemSharingContext(session: session, item: unknown, space: UITestFiles.space))

      let encrypted = CloudItem(
        id: "encrypted", name: "Private", url: UITestFiles.root.appendingPathComponent("Private"),
        isFolder: true, size: nil, modifiedAt: nil, etag: "\"synthetic\"", isEncryptedBoundary: true
      )
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [encrypted], sampleMode: true
      )
      XCTAssertNil(store.sharingContext(for: encrypted))
      let encryptedSession = try XCTUnwrap(store.searchContext())
      await assertUnavailable(
        store,
        context: ItemSharingContext(
          session: encryptedSession, item: encrypted, space: UITestFiles.space))
      XCTAssertEqual(store.items, [encrypted])
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    func testReplacedItemAndChangedSpaceRejectPreviouslyCapturedTarget() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      let replacement = CloudItem(
        id: "replacement", name: target.name, url: target.url, isFolder: false,
        size: target.size, modifiedAt: nil, etag: "\"replacement\"")
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [replacement],
        sampleMode: true)
      await assertUnavailable(store, context: context)
      let otherSpace = CloudSpace(
        id: "other", name: "Other",
        davRoot: UITestFiles.server.appendingPathComponent("dav/spaces/other"),
        rootItemID: "other-root")
      store.adoptUITest(
        account: UITestFiles.account, space: otherSpace, items: [target], sampleMode: true)
      await assertUnavailable(store, context: context)
      XCTAssertEqual(store.selectedSpace, otherSpace)
    }

    func testPreCancelledInspectionStopsBeforeSampleAndCredentialAdmission() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      let operation = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await store.inspectSharing(context: context)
      }
      do {
        _ = try await operation.value
        XCTFail("A pre-cancelled sharing inspection must stop before admission.")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertTrue(store.sharingContextIsCurrent(context))
      XCTAssertEqual(store.items, UITestFiles.items)
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    private var target: CloudItem { UITestFiles.items[2] }

    func testOrdinarySamplePublicLinkActionsStopBeforeCredentialsAndKeepState() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      for action in 0..<3 {
        do {
          switch action {
          case 0:
            _ = try await store.createPublicLink(
              PublicLinkDraft(password: "synthetic"), context: context)
          case 1: _ = try await store.retrievePublicLink(shareID: "share", context: context)
          default: _ = try await store.revokePublicLink(shareID: "share", context: context)
          }
          XCTFail("An ordinary sample launch cannot manage links.")
        } catch {
          guard let error = error as? AccountSharingError, case .sampleAccount = error else {
            XCTFail("Expected refusal before credential or service effects.")
            return
          }
        }
      }
      XCTAssertEqual(store.items, UITestFiles.items)
      XCTAssertTrue(store.library.transfers.isEmpty)
      XCTAssertTrue(store.library.offline.isEmpty)
    }

    func testStalePublicLinkActionRejectsBeforeSampleAdmission() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      await store.goBack()
      do {
        _ = try await store.createPublicLink(
          PublicLinkDraft(password: "synthetic"), context: context)
        XCTFail("A stale context cannot begin public-link creation.")
      } catch {
        guard let error = error as? AccountSharingError, case .unavailable = error else {
          XCTFail("Expected stale context before credential or sample branches.")
          return
        }
      }
      XCTAssertTrue(store.items.isEmpty)
      XCTAssertTrue(store.library.transfers.isEmpty)
    }

    private func fixture() -> AppStore {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items,
        sampleMode: true)
      return store
    }

    private func assertUnavailable(_ store: AppStore, context: ItemSharingContext) async {
      do {
        _ = try await store.inspectSharing(context: context)
        XCTFail("A stale or unadmitted sharing target must fail before external effects.")
      } catch {
        guard let error = error as? AccountSharingError, case .unavailable = error else {
          XCTFail("Expected a stale-target refusal before the sample or credential branch.")
          return
        }
      }
    }
  }
#endif
