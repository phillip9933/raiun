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

    func testVaultStaysWithActiveOwnerWhenUnrelatedSceneCloses() async throws {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: false)
      let browser = store.encryptedSpaceBrowser
      let owner = store.appLock.registerScene(state: .active, at: 1)
      let other = store.appLock.registerScene(state: .active, at: 1)
      let view = try XCTUnwrap(browser.start(in: store, ownerScene: owner))
      browser.biometricSceneChanged(.inactive, in: other)
      store.appLock.sceneChanged(other, to: .inactive, at: 2)
      browser.sceneDisconnected(other)
      store.appLock.unregisterScene(other, at: 3)
      XCTAssertTrue(browser.imageIsCurrent(view.id, ownerScene: owner, in: store))
      browser.biometricSceneChanged(.inactive, in: owner)
      assertClosed(browser.state(for: view.id, in: store))
      await browser.drain()
      let reopened = try XCTUnwrap(browser.start(in: store, ownerScene: owner))
      browser.sceneDisconnected(owner)
      assertClosed(browser.state(for: reopened.id, in: store))
      await browser.drain()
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

    func testVaultDetailsNeedTheLiveDirectoryAndOwnerScene() async throws {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: false)
      let browser = store.encryptedSpaceBrowser
      let owner = store.appLock.registerScene(state: .active, at: 1)
      let view = try XCTUnwrap(browser.start(in: store, ownerScene: owner))

      XCTAssertNil(
        browser.rowForDetails(UUID(), presentation: view.id, ownerScene: owner, in: store))
      store.appLock.sceneChanged(owner, to: .inactive, at: 2)
      XCTAssertNil(
        browser.rowForDetails(UUID(), presentation: view.id, ownerScene: owner, in: store))
      browser.revoke(view.id)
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
      guard case .markdown(let pages) = VaultPreview.render(source, name: "notes.MD") else {
        return XCTFail("Eligible in-memory Markdown stayed unformatted.")
      }
      XCTAssertEqual(pages, [source])
      let blocks = MarkdownPreviewBlock.render(try XCTUnwrap(pages.first))
      XCTAssertEqual(try XCTUnwrap(blocks.first).kind, .heading(1))
      XCTAssertTrue(
        blocks.allSatisfy { block in
          block.content.runs.allSatisfy { $0.link == nil && $0.imageURL == nil }
        })
      let large = String(repeating: "x", count: 16 * 1_024 + 1)
      guard case .markdown(let split) = VaultPreview.render(large, name: "large.md") else {
        return XCTFail("Larger Markdown did not use paged presentation.")
      }
      XCTAssertEqual(split.count, 2)
      XCTAssertTrue(split.allSatisfy { $0.utf8.count <= 16 * 1_024 })
      XCTAssertEqual(Data(split.joined().utf8), Data(large.utf8))
      guard case .plain(let value) = VaultPreview.render(large, name: "large.txt") else {
        return XCTFail("Plain text must never be parsed as Markdown.")
      }
      XCTAssertEqual(value, large)
    }

    func testEstimatedSizesUseListingLengthWithoutPreviewEligibility() throws {
      typealias Browser = EncryptedSpaceBrowser
      XCTAssertEqual(Browser.estimatedBytes(ciphertextBytes: 32, isFolder: false), 0)
      XCTAssertEqual(Browser.estimatedBytes(ciphertextBytes: 49, isFolder: false), 1)
      let large = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: 1_000_000)
      XCTAssertEqual(Browser.estimatedBytes(ciphertextBytes: large, isFolder: false), 1_000_000)
      for malformed: Int64 in [-1, 0, 31, 33, 48] {
        XCTAssertNil(Browser.estimatedBytes(ciphertextBytes: malformed, isFolder: false))
      }
      XCTAssertNil(Browser.estimatedBytes(ciphertextBytes: nil, isFolder: false))
      XCTAssertNil(Browser.estimatedBytes(ciphertextBytes: 49, isFolder: true))
    }

    func testVaultDirectoryPagesSliceFilteredRowsWithoutGapsAndClampIndex() {
      typealias Browser = EncryptedSpaceBrowser
      let rows = (0..<260).map { index in
        Browser.Row(
          id: UUID(), name: index == 127 || index == 128 ? ".hidden-\(index)" : "file-\(index)",
          isFolder: false)
      }
      let display = BrowserFileDisplay(showHidden: false)
      let visible = rows.filter { display.includes(name: $0.name) }
      XCTAssertEqual(visible.count, 258)

      let first = Browser.directoryPage(visible, index: 0)
      XCTAssertEqual(first.rows.count, Browser.directoryPageSize)
      XCTAssertEqual(first.firstItem, 1)
      XCTAssertEqual(first.lastItem, 128)
      XCTAssertFalse(first.hasPrevious)
      XCTAssertTrue(first.hasNext)

      let second = Browser.directoryPage(visible, index: 1)
      XCTAssertEqual(second.rows.count, Browser.directoryPageSize)
      XCTAssertEqual(second.firstItem, 129)
      XCTAssertEqual(second.lastItem, 256)
      XCTAssertEqual(second.rows.first?.id, visible[128].id)
      XCTAssertFalse(second.rows.contains { $0.name.hasPrefix(".hidden-") })

      let last = Browser.directoryPage(visible, index: 99)
      XCTAssertEqual(last.index, 2)
      XCTAssertEqual(last.rows.count, 2)
      XCTAssertEqual(last.firstItem, 257)
      XCTAssertEqual(last.lastItem, 258)
      XCTAssertFalse(last.hasNext)
      XCTAssertEqual(Browser.directoryPage(visible, index: -1).index, 0)
    }

    func testVaultDirectoryEmptyPageHasNoNavigationRange() {
      let page = EncryptedSpaceBrowser.directoryPage([], index: 0)
      XCTAssertTrue(page.rows.isEmpty)
      XCTAssertEqual(page.firstItem, 0)
      XCTAssertEqual(page.lastItem, 0)
      XCTAssertFalse(page.hasPrevious)
      XCTAssertFalse(page.hasNext)
    }

    func testDirectoryOrderGroupsFoldersThenNamesAndStableMetadataTies() {
      typealias Order = EncryptedSpaceBrowser.DirectoryOrder
      let folder = Order(isFolder: true, name: "z", encodedName: "z", identity: Data([1]))
      let file = Order(isFolder: false, name: "a", encodedName: "a", identity: Data([1]))
      XCTAssertTrue(folder.precedes(file))
      XCTAssertFalse(file.precedes(folder))
      let names = ["b", "a", "A"].map {
        Order(isFolder: false, name: $0, encodedName: "same", identity: Data([1]))
      }
      XCTAssertEqual(names.sorted { $0.precedes($1) }.map(\.name), ["A", "a", "b"])
      let first = Order(isFolder: false, name: "a", encodedName: "a", identity: Data([2]))
      let second = Order(isFolder: false, name: "a", encodedName: "b", identity: Data([1]))
      let third = Order(isFolder: false, name: "a", encodedName: "b", identity: Data([2]))
      XCTAssertTrue(first.precedes(second))
      XCTAssertTrue(second.precedes(third))
      XCTAssertFalse(third.precedes(third))
    }

    private func assertClosed(_ phase: EncryptedSpaceBrowser.Phase) {
      guard case .closed = phase else { return XCTFail("Expected a closed vault presentation.") }
    }
  }
#endif
