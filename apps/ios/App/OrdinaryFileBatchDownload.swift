import Combine
import Foundation
import RaiunCore

struct OrdinaryFileBatchDownloadScope: Sendable {
  static let maximumCount = OrdinaryFileBatchDownloadPolicy.maximumCount
  let id = UUID()
  let targets: [FileActionsTarget]
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
  private let connectionRevision: UUID
  @MainActor private final class Usage {
    var consumed = false
  }
  private let usage: Usage

  @MainActor
  init(items: [CloudItem], store: AppStore, scene: AppLockSceneState.ID) throws {
    guard !store.isUITest, let session = store.searchContext(), let space = store.selectedSpace,
      let revision = store.appLock.ownerSceneRevision(scene)
    else { throw CancellationError() }
    try OrdinaryFileBatchDownloadPolicy.validate(items, folder: store.folder ?? space.davRoot)
    targets = items.map {
      FileActionsTarget(session: session, space: space, folder: store.folder, item: $0)
    }
    self.scene = scene
    sceneRevision = revision
    connectionRevision = store.browsingConnectionRevision
    admission = try store.appLock.captureAdmission()
    usage = Usage()
    try requireCurrent(in: store)
  }

  static func validate(_ items: [CloudItem], folder: URL) throws {
    try OrdinaryFileBatchDownloadPolicy.validate(items, folder: folder)
  }

  @MainActor
  fileprivate func consume() throws {
    guard !usage.consumed else { throw CancellationError() }
    usage.consumed = true
  }

  @MainActor
  func requireCurrent(in store: AppStore, target: FileActionsTarget? = nil) throws {
    try Task.checkCancellation()
    try store.appLock.require(admission)
    guard !store.isUITest, store.appLock.ownerSceneRevision(scene) == sceneRevision,
      store.browsingConnectionRevision == connectionRevision,
      target?.isCurrent(in: store) ?? targets.allSatisfy({ $0.isCurrent(in: store) }),
      let accountID = targets.first?.session.account.id, store.library.isAccountAdmitted(accountID)
    else { throw CancellationError() }
  }
}

/// One foreground-owned batch. It never adopts an existing account transfer.
@MainActor
final class OrdinaryFileBatchDownload: ObservableObject {
  enum Outcome: Equatable, Sendable {
    case saved, savedWithCleanupPending, publicationUncertain, failed, cancelled, notStarted
  }
  struct Result: Equatable, Sendable {
    var outcomes: [Outcome]
    var saved: Int { outcomes.filter { $0 == .saved || $0 == .savedWithCleanupPending }.count }
    var cleanupPending: Bool { outcomes.contains(.savedWithCleanupPending) }
    var publicationUncertain: Bool { outcomes.contains(.publicationUncertain) }
    var failed: Int { outcomes.filter { $0 == .failed }.count }
    var cancelled: Int { outcomes.filter { $0 == .cancelled }.count }
    var notStarted: Int { outcomes.filter { $0 == .notStarted }.count }
  }

  struct Transfer: Sendable {
    let id: String
    let wait: @MainActor @Sendable () async -> Outcome
    let cancel: @MainActor @Sendable () -> Void
  }
  struct Driver {
    let requireCurrent: @MainActor () throws -> Void
    let enqueue: @MainActor (CloudItem) async throws -> Transfer?
  }

  struct Report: Equatable, Sendable {
    let scopeID: UUID
    var result: Result
  }

  @Published private(set) var running = false
  @Published private(set) var report: Report?
  var scopeID: UUID? { report?.scopeID }
  var result: Result { report?.result ?? Result(outcomes: []) }
  private var task: Task<Result, Never>?
  @MainActor
  private final class OwnedTransfer {
    let transfer: Transfer
    private var cancellationRequested = false
    private var settled = false
    init(_ transfer: Transfer) { self.transfer = transfer }
    func cancel() {
      guard !settled, !cancellationRequested else { return }
      cancellationRequested = true
      transfer.cancel()
    }
    func finish() { settled = true }
  }

  private var active: OwnedTransfer?
  private var identity: UUID?
  private var observers: [AnyCancellable] = []

  @discardableResult
  func start(_ scope: OrdinaryFileBatchDownloadScope, store: AppStore) throws -> Task<Result, Never>
  {
    try scope.requireCurrent(in: store)
    guard task == nil else { throw CancellationError() }
    try scope.consume()
    return try startObserved(
      batches: [scope.targets.map(\.item)], driver: store.batchDownloadDriver(scope),
      scopeID: scope.id,
      store: store)
  }

  @discardableResult
  func startObserved(
    batches: [[CloudItem]], driver: Driver, scopeID: UUID, store: AppStore
  ) throws -> Task<Result, Never> {
    let work = try start(batches: batches, driver: driver, scopeID: scopeID)
    let identity = self.identity
    // Observe authority changes, never retain the store through a subscription.
    let changed: @MainActor () -> Void = { [weak self, weak store] in
      Task { @MainActor [weak self, weak store] in
        guard let self, self.identity == identity, store != nil else { return }
        if (try? driver.requireCurrent()) == nil { self.cancel() }
      }
    }
    observers = [
      store.objectWillChange.sink { _ in changed() },
      store.appLock.objectWillChange.sink { _ in changed() },
    ]
    return work
  }

  @discardableResult
  func start(
    items: [CloudItem], driver: Driver, scopeID: UUID = UUID()
  ) throws -> Task<Result, Never> {
    try start(batches: [items], driver: driver, scopeID: scopeID)
  }

  @discardableResult
  func start(
    batches: [[CloudItem]], driver: Driver, scopeID: UUID = UUID()
  ) throws -> Task<Result, Never> {
    try Task.checkCancellation()
    guard task == nil, !batches.isEmpty,
      batches.allSatisfy({
        (1...OrdinaryFileBatchDownloadPolicy.maximumCount).contains($0.count)
      })
    else { throw CancellationError() }
    try driver.requireCurrent()
    let identity = UUID()
    self.identity = identity
    report = Report(
      scopeID: scopeID,
      result: Result(
        outcomes: Array(repeating: .notStarted, count: batches.reduce(0) { $0 + $1.count })))
    running = true
    let work = Task { [self] in
      defer {
        active = nil
        observers.removeAll()
        self.identity = nil
        task = nil
        running = false
      }
      var index = 0
      for batch in batches {
        for item in batch {
          let outcome = await download(item, driver: driver)
          report?.result.outcomes[index] = outcome
          guard outcome == .saved else { return result }
          index += 1
        }
      }
      return result
    }
    task = work
    return work
  }

  private func download(_ item: CloudItem, driver: Driver) async -> Outcome {
    do {
      try Task.checkCancellation()
      try driver.requireCurrent()
    } catch { return .notStarted }
    do {
      guard let transfer = try await driver.enqueue(item) else { return .notStarted }
      let owner = OwnedTransfer(transfer)
      active = owner
      // Cancellation can arrive while an uncooperative enqueue is suspended.
      if Task.isCancelled { owner.cancel() }
      let outcome = await withTaskCancellationHandler {
        await transfer.wait()
      } onCancel: {
        Task { @MainActor in owner.cancel() }
      }
      owner.finish()
      active = nil
      return outcome
    } catch {
      return Task.isCancelled || error is CancellationError ? .cancelled : .failed
    }
  }

  func cancel() {
    active?.cancel()
    task?.cancel()
  }

  /// UI cancellation cannot stop a newer batch owned by another browser/window.
  func cancel(scopeID: UUID) {
    guard self.scopeID == scopeID else { return }
    cancel()
  }

  func clearReport(scopeID: UUID) {
    guard !running, self.scopeID == scopeID else { return }
    report = nil
  }

  func drain() async { _ = await task?.value }
}

@MainActor
private final class OrdinaryFileDownloadReceipt {
  var outcome = OrdinaryFileBatchDownload.Outcome.failed
  var publicationRecovery: FileLibrary.DownloadPublicationRecovery?

  func settle(_ status: TransferEntry.Status) {
    if let publicationRecovery {
      switch publicationRecovery {
      case .cleanupPending: outcome = .savedWithCleanupPending
      case .uncertain: outcome = .publicationUncertain
      }
      return
    }
    switch status {
    case .completed: outcome = .saved
    case .cancelled: outcome = .cancelled
    default: outcome = .failed
    }
  }
}

extension AppStore {
  func captureOrdinaryFileBatchDownload(
    _ items: [CloudItem], scene: AppLockSceneState.ID
  ) throws -> OrdinaryFileBatchDownloadScope {
    try OrdinaryFileBatchDownloadScope(items: items, store: self, scene: scene)
  }

  fileprivate func batchDownloadDriver(
    _ scope: OrdinaryFileBatchDownloadScope
  ) -> OrdinaryFileBatchDownload.Driver {
    .init(
      requireCurrent: { [weak self] in
        guard let self else { throw CancellationError() }
        try scope.requireCurrent(in: self)
      },
      enqueue: { [weak self] item in
        guard let self else { throw CancellationError() }
        try scope.requireCurrent(in: self)
        guard let target = scope.targets.first(where: { $0.matches(item) }) else {
          throw CancellationError()
        }
        return try await self.enqueueCheckedOfflineDownload(
          target.item, in: target.space, account: target.session.account
        ) { [weak self] in
          guard let self else { throw CancellationError() }
          try scope.requireCurrent(in: self, target: target)
        }
      })
  }

  func enqueueCheckedOfflineDownload(
    _ item: CloudItem, in space: CloudSpace, account: SavedAccount,
    expecting previous: OfflineCatalog.ExistingCopy = .unrestricted,
    expectedAncestorIDs: [Data]? = nil,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> OrdinaryFileBatchDownload.Transfer? {
    try requireCurrent()
    let admission = try appLock.captureAdmission()
    let transport = browsingTransport(account, admission: admission, requireCurrent: requireCurrent)
    let client = OpenCloudClient(account: makeClient(account).account, transport: transport)
    let authorization = try await credential(account)
    try requireCurrent()
    let request = try await network {
      try await client.checkedDownloadRequest(
        for: item, in: space, credential: authorization,
        expectedAncestorIDs: expectedAncestorIDs,
        requireCurrent: { try await requireCurrent() })
    }
    try requireCurrent()
    let receipt = OrdinaryFileDownloadReceipt()
    guard
      let id = library.download(
        item: item, space: space, account: account, request: request,
        using: transport.downloader(for: item.url, in: space.davRoot),
        requireCurrent: requireCurrent, expecting: previous,
        onPublicationRecovery: { receipt.publicationRecovery = $0 },
        onSettled: { receipt.settle($0) })
    else { return nil }
    let library = self.library
    return .init(
      id: id,
      wait: {
        await library.waitForAccountTask(id)
        return receipt.outcome
      }, cancel: { library.cancel(id) })
  }
}
