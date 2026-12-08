import Foundation
import RaiunCore

private typealias InternalSharingOperation<Value: Sendable> =
  @Sendable (CloudAccount, CloudItem, CloudSpace, AccessCredential) async throws -> Value

extension AppStore {
  func searchShareRecipients(query: String, context: ItemSharingContext) async throws
    -> RecipientSearchPage
  {
    try await internalSharingOperation(context: context) { account, item, space, credential in
      try await RecipientSearchClient(account: account).search(
        query: query, for: item, in: space, credential: credential)
    }
  }

  func createInternalShare(
    _ recipient: ShareRecipient, permissions: Int, recipientContext: RecipientSearchContext,
    context: ItemSharingContext
  ) async throws -> InternalShareAcknowledgement {
    try await internalSharingOperation(context: context) { account, item, space, credential in
      try await InternalSharesClient(account: account).create(
        recipient, permissions: permissions, context: recipientContext,
        for: item, in: space, credential: credential)
    }
  }

  func revokeInternalShare(_ row: ItemShareRow, context: ItemSharingContext) async throws
    -> InternalShareAcknowledgement
  {
    try await internalSharingOperation(context: context) { account, item, space, credential in
      try await InternalSharesClient(account: account).revoke(
        row, for: item, in: space, credential: credential)
    }
  }

  func updateInternalShare(
    _ row: ItemShareRow, permissions: Int, context: ItemSharingContext,
    from scene: AppLockSceneState.ID
  ) async throws -> InternalShareAcknowledgement {
    let admission = try appLock.captureAdmission()
    try requireInternalShareEdit(context, from: scene, admission: admission)
    let result = try await internalSharingOperation(context: context) {
      account, item, space, credential in
      try await self.requireInternalShareEdit(context, from: scene, admission: admission)
      return try await InternalSharesClient(account: account).updatePermissions(
        row, permissions: permissions, for: item, in: space, credential: credential
      ) {
        try await self.requireInternalShareEdit(context, from: scene, admission: admission)
      }
    }
    try requireInternalShareEdit(context, from: scene, admission: admission)
    return result
  }

  private func requireInternalShareEdit(
    _ context: ItemSharingContext, from scene: AppLockSceneState.ID,
    admission: AppLockController.Admission
  ) throws {
    try appLock.require(admission)
    guard appLock.sceneIsActive(scene), sharingContextIsCurrent(context) else {
      throw AccountSharingError.unavailable
    }
  }

  private func internalSharingOperation<Value: Sendable>(
    context: ItemSharingContext, operation: @escaping InternalSharingOperation<Value>
  ) async throws -> Value {
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    // All sample modes stop here, including the separate public-link fixture.
    // Internal sharing has no synthetic account override or credential fallback.
    guard !isUITest else { throw AccountSharingError.sampleAccount }
    let saved = context.session.account
    let authorization = try await credential(saved)
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    let account = CloudAccount(
      id: saved.id, server: saved.server, displayName: saved.displayName)
    let item = context.item
    let space = context.space
    let result = try await checkedSearchResult(context: context.session) {
      try await operation(account, item, space, authorization)
    }
    try Task.checkCancellation()
    guard sharingContextIsCurrent(context) else { throw AccountSharingError.unavailable }
    return result
  }
}
