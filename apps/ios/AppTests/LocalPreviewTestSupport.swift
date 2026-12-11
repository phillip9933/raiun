#if DEBUG
  import Foundation
  import QuickLook
  import RaiunCore
  import XCTest
  @testable import Raiun

  @MainActor
  final class PreviewLifecycleDriver {
    var protected = true
    var supported = true
    private(set) var controllers: [QLPreviewController] = []
    private var completions: [@MainActor @Sendable () -> Void] = []
    private var visible = Set<ObjectIdentifier>()
    private var ended = Set<ObjectIdentifier>()
    private(set) var dismissals = 0

    func presenter() -> LocalPreviewPresenter {
      LocalPreviewPresenter(
        testDriver: LocalPreviewTestDriver(
          protectedDataAvailable: { self.protected }, canPreview: { _ in self.supported },
          present: { controller, completion in
            self.controllers.append(controller)
            self.completions.append(completion)
          },
          visible: { self.visible.contains(ObjectIdentifier($0)) },
          dismiss: { controller, completion in
            self.dismissals += 1
            self.visible.remove(ObjectIdentifier(controller))
            self.ended.insert(ObjectIdentifier(controller))
            completion()
          }))
    }

    func appeared(_ index: Int = 0) {
      if !ended.contains(ObjectIdentifier(controllers[index])) {
        visible.insert(ObjectIdentifier(controllers[index]))
      }
      completions[index]()
    }
    func completionWithoutAppearance(_ index: Int = 0) { completions[index]() }
    func dismissed(_ presenter: LocalPreviewPresenter, index: Int = 0) {
      let controller = controllers[index]
      presenter.previewControllerWillDismiss(controller)
      visible.remove(ObjectIdentifier(controller))
      ended.insert(ObjectIdentifier(controller))
      presenter.previewControllerDidDismiss(controller)
    }
  }

  @MainActor
  final class LocalPreviewHarness {
    let data = FavoritesHostData()
    let root: URL
    let catalog: OfflineCatalog
    let record: OfflineRecord
    let url: URL
    let store = AppStore()
    let disk: RecentsDisk
    let driver = PreviewLifecycleDriver()
    let presenter: LocalPreviewPresenter
    private(set) var receipts: [LocalPreviewReceipt] = []
    private(set) var resolutions = 0

    init(
      test: XCTestCase, mayRemoveFixture: @escaping @MainActor @Sendable () -> Bool = { true }
    ) throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "preview-hosted-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      catalog = OfflineCatalog(root: root.appendingPathComponent("Offline", isDirectory: true))
      record = OfflineRecord(accountID: data.accountID, item: data.item, spaceID: data.space.id)
      let pending = try catalog.stagingURL(for: record)
      try Data("hello world\n".utf8).write(to: pending, options: .completeFileProtection)
      url = try catalog.commit(record, downloadedFile: pending)
      disk = try RecentsDisk(root: root)
      presenter = driver.presenter()
      store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: false)
      store.recents.installTestServices(
        RecentsServices(
          disk: disk, authorization: { throw CloudError.invalidCredential },
          resolve: { _, _ in throw CloudError.network }))
      let store = store
      let root = root
      let presenter = presenter
      test.addTeardownBlock {
        await presenter.invalidate()
        await store.drainRecents()
        if await mayRemoveFixture() { try? FileManager.default.removeItem(at: root) }
      }
    }

    func begin(record target: OfflineRecord? = nil) throws {
      let account = data.account
      let admission = store.recents.admissionTicket
      try presenter.present(
        record: target ?? record, account: account, admission: admission,
        current: {
          self.store.selectedAccount == account && self.store.recents.admissionTicket == admission
        },
        fileURL: {
          self.resolutions += 1
          return try self.catalog.fileURL(for: self.record)
        },
        onPresented: {
          self.receipts.append($0)
          self.store.recordPreview($0)
        })
    }

    func load() async throws {
      let context = try XCTUnwrap(store.recentContext())
      await store.loadRecents(context: context)
    }
  }
#endif
