import Foundation
import RaiunCore

extension AppStore {
  func serverConnectionIsCurrent(_ context: AccountSearchContext, in scene: AppLockSceneState.ID)
    -> Bool
  {
    !isUITest && searchContextIsCurrent(context) && appLock.sceneIsActive(scene)
      && selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
  }

  func testServerConnection(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> ServerConnectionResult {
    let admission = try appLock.captureAdmission()
    return try await ServerConnectionProbe(server: context.account.server).check {
      try await self.requireServerConnection(
        context, in: scene, revision: revision, admission: admission)
    }
  }

  private func requireServerConnection(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard serverConnectionIsCurrent(context, in: scene),
      appLock.activeSceneRevision(scene) == revision
    else { throw CancellationError() }
  }
}
