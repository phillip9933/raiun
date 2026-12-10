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

    func testImagePreviewRequiresExactActiveOwnerSceneRevision() async throws {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: false)
      let browser = store.encryptedSpaceBrowser
      let owner = store.appLock.registerScene(state: .active, at: 1)
      let other = store.appLock.registerScene(state: .active, at: 1)
      let view = try XCTUnwrap(browser.start(in: store, ownerScene: owner))
      XCTAssertTrue(browser.imageIsCurrent(view.id, ownerScene: owner, in: store))
      XCTAssertFalse(browser.imageIsCurrent(view.id, ownerScene: other, in: store))
      XCTAssertFalse(browser.imageIsCurrent(view.id, ownerScene: nil, in: store))
      store.appLock.sceneChanged(owner, to: .inactive, at: 2)
      XCTAssertFalse(browser.imageIsCurrent(view.id, ownerScene: owner, in: store))
      store.appLock.sceneChanged(owner, to: .active, at: 3)
      XCTAssertFalse(browser.imageIsCurrent(view.id, ownerScene: owner, in: store))
      // No network work can start before the queued inventory task is revoked.
      browser.revoke(view.id)
      await browser.drain()
      let textOnly = try XCTUnwrap(browser.start(in: store))
      XCTAssertFalse(browser.imageIsCurrent(textOnly.id, ownerScene: owner, in: store))
      browser.revoke(textOnly.id)
      await browser.drain()
    }

    func testVaultMarkdownUsesInertPreviewAndKeepsLargerTextReadable() throws {
      typealias VaultPreview = EncryptedSpaceBrowser.TextPreview
      XCTAssertTrue(VaultPreview.supports(name: "notes.TXT"))
      XCTAssertTrue(VaultPreview.supports(name: "notes.MD"))
      XCTAssertTrue(VaultPreview.supports(name: "notes.markdown"))
      XCTAssertFalse(VaultPreview.supports(name: "notes.md.html"))
      XCTAssertFalse(VaultPreview.supports(name: "photo.jpg"))
      let source = "# Preview\n\n[A link](https://example.invalid/test)"
      guard case .markdown(let blocks) = VaultPreview.render(source, name: "notes.MD") else {
        return XCTFail("Eligible in-memory Markdown stayed unformatted.")
      }
      XCTAssertEqual(try XCTUnwrap(blocks.first).kind, .heading(1))
      XCTAssertTrue(
        blocks.allSatisfy { block in
          block.content.runs.allSatisfy { $0.link == nil && $0.imageURL == nil }
        })
      let large = String(repeating: "x", count: 16 * 1_024 + 1)
      guard case .plain(let value) = VaultPreview.render(large, name: "large.md") else {
        return XCTFail("Markdown parsing went beyond the presentation limit.")
      }
      XCTAssertEqual(value, large)
    }

    private func assertClosed(_ phase: EncryptedSpaceBrowser.Phase) {
      guard case .closed = phase else { return XCTFail("Expected a closed vault presentation.") }
    }
  }
#endif
