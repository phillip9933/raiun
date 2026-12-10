import Foundation
import RaiunCore

extension AppStore {
  func accountShareInventory(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> AccountShareInventory {
    let result = try await withAccountShareInventoryClient(
      context, in: scene, sceneRevision: sceneRevision
    ) { client, authorization, requireCurrent in
      try await client.accountInventory(credential: authorization, requireCurrent: requireCurrent)
    }
    guard result.accountID.utf8.elementsEqual(context.account.id.utf8),
      result.server.absoluteString.utf8.elementsEqual(context.account.server.absoluteString.utf8)
    else { throw CloudError.invalidResponse }
    return result
  }

  func accountShareInventoryDetails(
    for row: AccountShareInventoryRow, in inventory: AccountShareInventory,
    context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> AccountShareInventoryDetails {
    try await withAccountShareInventoryClient(context, in: scene, sceneRevision: sceneRevision) {
      client, authorization, requireCurrent in
      try await client.accountInventoryDetails(
        for: row, in: inventory, credential: authorization, requireCurrent: requireCurrent)
    }
  }

  private func withAccountShareInventoryClient<Result: Sendable>(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, sceneRevision: UUID,
    perform: @escaping @Sendable (
      ItemSharingClient, AccessCredential, @Sendable () async throws -> Void
    ) async throws -> Result
  ) async throws -> Result {
    try Task.checkCancellation()
    guard receivedSharesAreCurrent(context, in: scene),
      appLock.ownerSceneRevision(scene) == sceneRevision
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
      try await perform(client, authorization) {
        try await self.requireAccountShareInventory(
          context, in: scene, revision: sceneRevision, admission: admission)
      }
    }
    try requireAccountShareInventory(
      context, in: scene, revision: sceneRevision, admission: admission)
    return result
  }

  private func requireAccountShareInventory(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, revision: UUID,
    admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try appLock.require(admission)
    guard receivedSharesAreCurrent(context, in: scene),
      appLock.ownerSceneRevision(scene) == revision,
      selectedAccount?.id.utf8.elementsEqual(context.account.id.utf8) == true,
      selectedAccount?.server.absoluteString.utf8.elementsEqual(
        context.account.server.absoluteString.utf8) == true
    else { throw CancellationError() }
  }
}
