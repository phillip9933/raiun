import Combine
import Foundation
import RaiunCore

@MainActor
protocol DownloadPowerSource: AnyObject {
  var connected: Bool { get }
  func begin(onLoss: @escaping @MainActor @Sendable () -> Void)
  func end()
}

struct FolderBackupSummary: Sendable {
  var uploaded = 0
  var alreadyPresent = 0
  var identical = 0
}

enum FolderBackupRunError: LocalizedError {
  case busy, destinationChanged, fileStopped

  var errorDescription: String? {
    switch self {
    case .busy: "Wait for the current folder backup to finish or stop."
    case .destinationChanged: "The backup destination changed. Choose the destination again."
    case .fileStopped:
      "Backup stopped at a file. Check its status in Transfers and review the destination before retrying."
    }
  }
}

@MainActor
final class FolderBackupRunCoordinator: ObservableObject {
  @Published private(set) var running = false
  @Published private(set) var folderHealth: FolderBackupHealth?
  @Published private(set) var automaticPairID: UUID?
  @Published private(set) var automaticReviewNeeded = Set<UUID>()
  @Published private(set) var waitingForPower = Set<UUID>()
  @Published private(set) var waitingForStableEdit = Set<UUID>()
  private var editSamples: [UUID: FolderSyncAutomaticPlan.EditSamples] = [:]

  func takeEditSamples(for id: UUID) -> FolderSyncAutomaticPlan.EditSamples? {
    waitingForStableEdit.remove(id)
    return editSamples.removeValue(forKey: id)
  }

  func finishAutomaticPass(for id: UUID, plan: FolderSyncAutomaticPlan) {
    editSamples[id] = plan.editSamples
    if plan.waitingForStableEdit { waitingForStableEdit.insert(id) }
    automaticResult(for: id, needsReview: plan.needsReview, complete: !plan.hasMore)
  }

  private var powerCheck: (@MainActor () -> Bool)?
  var syncRefresh: SyncRefresh?
  @Published var syncRefreshUnavailable = false
  private var nextAttempt: [UUID: ContinuousClock.Instant] = [:]

  func resetAutomaticSchedule(for id: UUID) {
    _ = takeEditSamples(for: id)
    waitingForPower.remove(id)
    nextAttempt[id] = nil
    automaticReviewNeeded.remove(id)
  }

  func automaticDeadline(for id: UUID, now: ContinuousClock.Instant = .now)
    -> ContinuousClock.Instant
  {
    if let deadline = nextAttempt[id] { return deadline }
    let deadline = now.advanced(by: .seconds(900))
    nextAttempt[id] = deadline
    return deadline
  }

  func deferAutomaticRun(for id: UUID, now: ContinuousClock.Instant = .now) {
    nextAttempt[id] = now.advanced(by: .seconds(900))
  }

  func claimBackgroundSync(_ request: SyncRefresh, now: ContinuousClock.Instant) -> Bool {
    guard !running, request.due <= now, nextAttempt[request.pairID] == request.due else {
      return false
    }
    deferAutomaticRun(for: request.pairID, now: now)
    return true
  }

  func automaticResult(for id: UUID, needsReview: Bool, complete: Bool) {
    if needsReview {
      automaticReviewNeeded.insert(id)
    } else if complete {
      automaticReviewNeeded.remove(id)
    }
  }

  func requireAutomaticPower(for id: UUID) throws {
    guard automaticPairID == id, let powerCheck, !powerCheck() else { return }
    waitingForPower.insert(id)
    cancel()
    throw CancellationError()
  }

  private var task: Task<FolderBackupSummary, Error>?
  private var syncScene: AppLockSceneState.ID?

  func stopBackgroundSync() {
    if automaticPairID != nil && syncScene == nil { cancel() }
  }

  func stopSync(in scene: AppLockSceneState.ID) {
    if syncScene == scene { cancel() }
  }

  func start(
    revoke: @escaping @Sendable () -> Void = {},
    syncScene: AppLockSceneState.ID? = nil,
    folderHealth: FolderBackupHealth? = nil,
    automaticPairID: UUID? = nil,
    power: (any DownloadPowerSource)? = nil,
    _ operation: @escaping @MainActor () async throws -> FolderBackupSummary
  ) throws -> Task<FolderBackupSummary, Error> {
    try Task.checkCancellation()
    guard task == nil, !running else { throw FolderBackupRunError.busy }
    let work = Task {
      defer {
        power?.end()
        powerCheck = nil
        revoke()
        task = nil
        self.syncScene = nil
        self.automaticPairID = nil
        self.folderHealth = nil
        running = false
      }
      try Task.checkCancellation()
      if let automaticPairID {
        waitingForPower.remove(automaticPairID)
        if let power {
          power.begin { [weak self] in
            guard let self, self.automaticPairID == automaticPairID else { return }
            self.waitingForPower.insert(automaticPairID)
            self.cancel()
          }
          powerCheck = { power.connected }
          guard power.connected else {
            waitingForPower.insert(automaticPairID)
            return FolderBackupSummary()
          }
        }
      }
      return try await withTaskCancellationHandler {
        try await operation()
      } onCancel: {
        revoke()
      }
    }
    task = work
    self.syncScene = syncScene
    self.automaticPairID = automaticPairID
    self.folderHealth = folderHealth
    running = true
    return work
  }

  func skippedFolderFile() { folderHealth?.skippedFile() }

  func beginFolderFile(transferID: String) {
    guard !Task.isCancelled else { return }
    folderHealth?.beginFile(transferID: transferID)
  }

  func finishFolderFile(transferID: String) {
    guard !Task.isCancelled else { return }
    folderHealth?.finishFile(transferID: transferID)
  }

  func cancel() { task?.cancel() }
  func drain() async { _ = try? await task?.value }
}
