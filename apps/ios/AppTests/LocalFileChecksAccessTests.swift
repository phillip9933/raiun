#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class LocalFileChecksAccessTests: XCTestCase {
    func testOnlyCurrentSavedTextIsReadAndReplacementRetiresResults() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath().standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let account = UITestFiles.account
      let space = UITestFiles.space
      let bytes = Data("sample text".utf8)
      func item(_ version: String) -> CloudItem {
        CloudItem(
          id: "notes", name: "notes.txt", url: space.davRoot.appendingPathComponent("notes.txt"),
          isFolder: false, size: Int64(bytes.count), modifiedAt: nil, etag: version,
          listedContentType: "text/plain")
      }
      let current = item("\"current\"")
      let catalog = OfflineCatalog(root: root.appendingPathComponent("Offline"))
      func save(_ file: CloudItem, replacing old: OfflineRecord? = nil) throws -> OfflineRecord {
        let record = OfflineRecord(accountID: account.id, item: file, spaceID: space.id)
        let staging = try catalog.stagingURL(for: record)
        try bytes.write(to: staging)
        _ = try catalog.commit(record, downloadedFile: staging, replacing: old)
        return record
      }
      let saved = try save(current)
      let library = FileLibrary(storageRoot: root)
      let store = AppStore(testLibrary: library)
      store.adoptUITest(account: account, space: space, items: [current], sampleMode: false)
      try library.restore(accounts: [account])
      library.admit(account.id)
      library.selectAccount(account.id)
      let scene = store.appLock.registerScene(state: .active, at: 0)
      let access = try XCTUnwrap(
        LocalFileChecksAccess(items: [current], scene: scene, store: store))
      let result = try await access.run(.text("SAMPLE"), in: store)
      XCTAssertEqual(result.groups, [[current]])
      XCTAssertEqual(result.skipped, 0)
      _ = try save(item("\"other\""), replacing: saved)
      library.selectAccount(account.id)
      XCTAssertFalse(access.isCurrent(in: store))
      let stale = try XCTUnwrap(
        LocalFileChecksAccess(items: [current], scene: scene, store: store))
      let partial = try await stale.run(.text("sample"), in: store)
      XCTAssertTrue(partial.groups.isEmpty)
      XCTAssertEqual(partial.skipped, 1)
      store.appLock.sceneChanged(scene, to: .inactive, at: 1)
      XCTAssertFalse(stale.isCurrent(in: store))
    }
  }
#endif
