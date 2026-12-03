#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  private actor SearchResultGate {
    private var entered = false
    private var continuation: CheckedContinuation<String, Never>?

    func immediateResult() -> String {
      entered = true
      return "synthetic result"
    }

    func result() async -> String {
      entered = true
      // Deliberately ignore cancellation to exercise the publication boundary.
      return await withCheckedContinuation { continuation = $0 }
    }

    func hasEntered() -> Bool { entered }

    func release() {
      continuation?.resume(returning: "synthetic result")
      continuation = nil
    }
  }

  @MainActor
  final class AccountSearchTests: XCTestCase {
    func testMissingAccountCannotStartSearch() {
      XCTAssertNil(AppStore().searchContext())
    }

    func testSearchContextCapturesAccountWithoutChangingBrowser() throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      XCTAssertEqual(context.account, store.selectedAccount)
      XCTAssertTrue(store.searchContextIsCurrent(context))
      XCTAssertEqual(store.selectedSpace?.id, "personal")
      XCTAssertEqual(store.items.count, 1)
    }

    func testAccountChangeRefusesSearchBeforeCredentialAccess() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let originalSpace = try XCTUnwrap(store.selectedSpace)
      let other = SavedAccount(
        id: "different", server: URL(string: "https://other.example.invalid")!,
        username: "other", displayName: "Other")
      store.adoptUITest(account: other, space: originalSpace, items: [])
      do {
        _ = try await store.search("plan", context: context)
        XCTFail("A stale account must not start a search.")
      } catch { XCTAssertTrue(error is AccountSearchError) }
      XCTAssertEqual(store.selectedAccount, other)
      XCTAssertTrue(store.items.isEmpty)
    }

    func testNavigationGenerationInvalidatesCapturedSearch() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      await store.goBack()
      XCTAssertFalse(store.searchContextIsCurrent(context))
      do {
        _ = try await store.search("plan", context: context)
        XCTFail("A stale navigation session must not acquire credentials.")
      } catch { XCTAssertTrue(error is AccountSearchError) }
    }

    func testCancelledSearchStopsBeforeCredentials() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let task = Task { try await store.search("plan", context: context) }
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled search must not reach credential access.")
      } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCurrentSearchResultPassesAdmissionWithoutChangingBrowser() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let originalItems = store.items
      let result = try await store.checkedSearchResult(context: context) { "synthetic result" }

      XCTAssertEqual(result, "synthetic result")
      XCTAssertTrue(store.searchContextIsCurrent(context))
      XCTAssertEqual(store.items, originalItems)
    }

    func testLateSearchResultCannotCrossAccountChange() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let space = try XCTUnwrap(store.selectedSpace)
      let gate = SearchResultGate()
      defer { Task { await gate.release() } }
      let task = Task {
        try await store.checkedSearchResult(context: context) { await gate.result() }
      }
      try await waitUntilEntered(gate)
      let other = SavedAccount(
        id: "different", server: URL(string: "https://other.example.invalid")!,
        username: "other", displayName: "Other")
      store.adoptUITest(account: other, space: space, items: [])
      await gate.release()

      do {
        _ = try await task.value
        XCTFail("An old account's delayed result must not be published.")
      } catch { XCTAssertTrue(error is AccountSearchError) }
      XCTAssertEqual(store.selectedAccount, other)
      XCTAssertTrue(store.items.isEmpty)
    }

    func testLateSearchResultCannotCrossNavigationGeneration() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let gate = SearchResultGate()
      defer { Task { await gate.release() } }
      let task = Task {
        try await store.checkedSearchResult(context: context) { await gate.result() }
      }
      try await waitUntilEntered(gate)
      await store.goBack()
      await gate.release()

      do {
        _ = try await task.value
        XCTFail("A delayed result must not restore a departed browser location.")
      } catch { XCTAssertTrue(error is AccountSearchError) }
      XCTAssertNil(store.selectedSpace)
      XCTAssertNil(store.folder)
      XCTAssertTrue(store.items.isEmpty)
    }

    func testCancelledPublicationGuardNeverStartsOperation() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let gate = SearchResultGate()
      let task = Task {
        try await store.checkedSearchResult(context: context) { await gate.immediateResult() }
      }
      task.cancel()

      do {
        _ = try await task.value
        XCTFail("A cancelled operation must not start.")
      } catch { XCTAssertTrue(error is CancellationError) }
      let entered = await gate.hasEntered()
      XCTAssertFalse(entered)
    }

    func testCancellationRejectsLateResultEvenWhenOperationIgnoresCancellation() async throws {
      let store = fixture()
      let context = try XCTUnwrap(store.searchContext())
      let gate = SearchResultGate()
      defer { Task { await gate.release() } }
      let task = Task {
        try await store.checkedSearchResult(context: context) { await gate.result() }
      }
      try await waitUntilEntered(gate)
      task.cancel()
      await gate.release()

      do {
        _ = try await task.value
        XCTFail("Cancellation must refuse a late result from noncooperative work.")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertTrue(store.searchContextIsCurrent(context))
      XCTAssertEqual(store.items.count, 1)
    }

    private func waitUntilEntered(_ gate: SearchResultGate) async throws {
      enum WaitError: Error { case timeout }
      let deadline = ContinuousClock.now + .seconds(5)
      while !(await gate.hasEntered()) {
        guard ContinuousClock.now < deadline else {
          XCTFail("The synthetic search operation did not start.")
          throw WaitError.timeout
        }
        try await Task.sleep(for: .milliseconds(10))
      }
    }

    private func fixture() -> AppStore {
      let server = URL(string: "https://cloud.example.invalid")!
      let root = server.appendingPathComponent("dav/spaces/personal", isDirectory: true)
      let account = SavedAccount(
        id: "synthetic", server: server, username: "fixture", displayName: "Sample")
      let space = CloudSpace(id: "personal", name: "Personal", davRoot: root, rootItemID: "root")
      let item = CloudItem(
        id: "plan", name: "Plan.txt", url: root.appendingPathComponent("Plan.txt"),
        isFolder: false, size: 12, modifiedAt: nil, etag: "\"version\"")
      let store = AppStore()
      store.adoptUITest(account: account, space: space, items: [item])
      return store
    }
  }
#endif
