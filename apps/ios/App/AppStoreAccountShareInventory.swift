import Foundation
import RaiunCore
import UIKit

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

  func revokeAccountInventoryShare(
    _ review: AccountShareInventoryDetails, context: AccountSearchContext,
    scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> AccountShareInventory {
    try await withAccountShareInventoryClient(
      context, in: scene, sceneRevision: sceneRevision, mutating: true
    ) { client, authorization, requireCurrent in
      try await client.revokeAccountShare(
        review, credential: authorization, requireCurrent: requireCurrent)
    }
  }

  func revokePublicInventoryLink(
    _ review: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> AccountShareInventory {
    try await withAccountShareInventoryClient(
      context, in: scene, sceneRevision: sceneRevision, mutating: true
    ) { client, authorization, requireCurrent in
      try await client.revokePublicLinkResource(
        review, in: inventory, credential: authorization, requireCurrent: requireCurrent)
    }
  }

  func locatePublicInventoryResource(
    _ review: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> SearchLocation {
    try await withAccountShareInventoryClient(context, in: scene, sceneRevision: sceneRevision) {
      client, authorization, requireCurrent in
      try await client.locatePublicLinkResource(
        review, in: inventory, credential: authorization, requireCurrent: requireCurrent)
    }
  }

  func retrievePublicInventoryLink(
    _ review: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> TransientPublicLink {
    try await withAccountShareInventoryClient(
      context, in: scene, sceneRevision: sceneRevision, requiresProtectedData: true
    ) { client, authorization, requireCurrent in
      try await client.retrievePublicLinkResource(
        review, in: inventory, credential: authorization, requireCurrent: requireCurrent)
    }
  }

  func locateAccountInventoryResource(
    _ review: AccountShareInventoryDetails, in inventory: AccountShareInventory,
    context: AccountSearchContext, scene: AppLockSceneState.ID, sceneRevision: UUID
  ) async throws -> SearchLocation {
    try await withAccountShareInventoryClient(context, in: scene, sceneRevision: sceneRevision) {
      client, authorization, requireCurrent in
      try await client.locateAccountShareResource(
        review, in: inventory, credential: authorization, requireCurrent: requireCurrent)
    }
  }

  private func withAccountShareInventoryClient<Result: Sendable>(
    _ context: AccountSearchContext, in scene: AppLockSceneState.ID, sceneRevision: UUID,
    mutating: Bool = false, requiresProtectedData: Bool = false,
    perform: @escaping @Sendable (
      ItemSharingClient, AccessCredential, @escaping @Sendable () async throws -> Void
    ) async throws -> Result
  ) async throws -> Result {
    try Task.checkCancellation()
    guard receivedSharesAreCurrent(context, in: scene),
      appLock.ownerSceneRevision(scene) == sceneRevision
    else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let account = context.account
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try self.requireAccountShareInventory(
        context, in: scene, revision: sceneRevision, admission: admission)
      if mutating || requiresProtectedData {
        guard UIApplication.shared.applicationState == .active,
          UIApplication.shared.isProtectedDataAvailable
        else { throw CancellationError() }
      }
    }
    try requireCurrent()
    let authorization = try await credential(account)
    try requireCurrent()
    let client = ItemSharingClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    let operation: @Sendable () async throws -> Result = {
      try await perform(client, authorization) { try await requireCurrent() }
    }
    if mutating {
      let result = try await networkMutation(
        operation, onRetired: { _ in InternalShareError.outcomeUncertain })
      do { try requireCurrent() } catch { throw InternalShareError.outcomeUncertain }
      return result
    }
    let result = try await checkedSearchResult(context: context, operation: operation)
    try requireCurrent()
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
