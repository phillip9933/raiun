import Foundation
import RaiunCore

extension AppStore {
  func accountShareInventory(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> AccountShareInventory {
    try Task.checkCancellation()
    guard receivedSharesAreCurrent(context, in: scene),
      appLock.activeSceneRevision(scene) == sceneRevision
    else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let account = context.account
    try requireAccountShareInventory(
      context, in: scene, revision: sceneRevision, admission: admission)
    let authorization = try await credential(account)
    try requireAccountShareInventory(
      context, in: scene, revision: sceneRevision, admission: admission)
    let client = ItemSharingClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let result = try await checkedSearchResult(context: context) {
      try await client.accountInventory(credential: authorization) {
        try await self.requireAccountShareInventory(
          context, in: scene, revision: sceneRevision, admission: admission)
      }
    }
    try requireAccountShareInventory(
      context, in: scene, revision: sceneRevision, admission: admission)
    guard result.accountID.utf8.elementsEqual(account.id.utf8),
      result.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    else { throw CloudError.invalidResponse }
    return result
  }

  private func requireAccountShareInventory(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard receivedSharesAreCurrent(context, in: scene),
      appLock.activeSceneRevision(scene) == revision,
      selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true,
      selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
    else { throw CancellationError() }
  }
}
