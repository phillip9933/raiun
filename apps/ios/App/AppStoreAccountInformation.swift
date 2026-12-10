import Foundation
import RaiunCore

extension AppStore {
  func accountInformationIsCurrent(_ context: AccountSearchContext, in scene: AppLockSceneState.ID)
    -> Bool
  {
    !isUITest && searchContextIsCurrent(context) && appLock.sceneIsActive(scene)
      && selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
  }

  func accountInformation(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID
  ) async throws -> AccountInformation {
    try Task.checkCancellation()
    let admission = try appLock.captureAdmission()
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let authorization = try await credential(context.account)
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    let client = AccountInformationClient(server: context.account.server)
    let profile = try await checkedSearchResult(context: context) {
      try await self.requireAccountInformation(
        context, in: scene, revision: revision, admission: admission)
      return try await client.read(credential: authorization)
    }
    try requireAccountInformation(context, in: scene, revision: revision, admission: admission)
    return profile
  }

  private func requireAccountInformation(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard accountInformationIsCurrent(context, in: scene),
      appLock.activeSceneRevision(scene) == revision
    else { throw CancellationError() }
  }
}
