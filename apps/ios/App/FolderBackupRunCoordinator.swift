import Combine
import Foundation

struct FolderBackupSummary: Sendable {
  var uploaded = 0
  var alreadyPresent = 0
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
  private var task: Task<FolderBackupSummary, Error>?
  private var syncScene: AppLockSceneState.ID?

  func stopSync(in scene: AppLockSceneState.ID) {
    if syncScene == scene { cancel() }
  }

  func start(
    revoke: @escaping @Sendable () -> Void = {},
    syncScene: AppLockSceneState.ID? = nil,
    folderHealth: FolderBackupHealth? = nil,
    _ operation: @escaping @MainActor () async throws -> FolderBackupSummary
  ) throws -> Task<FolderBackupSummary, Error> {
    try Task.checkCancellation()
    guard task == nil, !running else { throw FolderBackupRunError.busy }
    let work = Task {
      defer {
        revoke()
        task = nil
        self.syncScene = nil
        self.folderHealth = nil
        running = false
      }
      try Task.checkCancellation()
      return try await withTaskCancellationHandler {
        try await operation()
      } onCancel: {
        revoke()
      }
    }
    task = work
    self.syncScene = syncScene
    self.folderHealth = folderHealth
    running = true
    return work
  }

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
