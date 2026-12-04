#if DEBUG && RAIUN_VAULT_LINKED
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class EncryptedSpaceBrowserTests: XCTestCase {
    func testSealedStoreAndSampleAccountRefuseInventoryAdmission() {
      let store = AppStore()
      XCTAssertNil(store.encryptedSpaceBrowser.start(in: store))
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: true)
      XCTAssertNil(store.encryptedSpaceBrowser.start(in: store))
    }

    func testRevocationClosesProjectionBeforeDrainAndOldSheetCannotCloseNewPresentation()
      async throws
    {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: false)
      let browser = store.encryptedSpaceBrowser
      let old = try XCTUnwrap(browser.start(in: store))
      XCTAssertNil(browser.start(in: store))
      // No suspension between admission and invalidation, so requests cannot start.
      browser.revoke(old.id)
      assertClosed(browser.state(for: old.id, in: store))
      XCTAssertNil(browser.start(in: store))
      await browser.drain()

      let current = try XCTUnwrap(browser.start(in: store))
      XCTAssertNotEqual(old.id, current.id)
      browser.revoke(old.id)
      assertClosed(browser.state(for: old.id, in: store))
      guard case .loading = browser.state(for: current.id, in: store) else {
        return XCTFail("The older sheet revoked the new presentation.")
      }
      browser.revoke(current.id)
      await browser.drain()
    }

    func testAppLockRevokesBeforeRequestCanStart() async throws {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: false)
      let browser = store.encryptedSpaceBrowser
      let view = try XCTUnwrap(browser.start(in: store))
      store.appLock.lock()
      assertClosed(browser.state(for: view.id, in: store))
      XCTAssertTrue(browser.enteredPassword(for: view.id, in: store).isEmpty)
      await browser.drain()
      XCTAssertNil(browser.start(in: store))
    }

    private func assertClosed(_ phase: EncryptedSpaceBrowser.Phase) {
      guard case .closed = phase else { return XCTFail("Expected a closed vault presentation.") }
    }
  }
#endif
