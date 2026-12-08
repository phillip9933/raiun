import Combine
import Foundation
import RaiunCore

@MainActor
struct NotificationDismissalServices {
  let context: AccountSearchContext
  let current: @MainActor () -> Bool
  let invalidations: AnyPublisher<Void, Never>
  let dismiss: @MainActor ([String]) async throws -> Void
}

extension AppStore {
  func notificationDismissalServices(
    context: AccountSearchContext, sceneIsActive: @escaping @MainActor () -> Bool
  ) throws -> NotificationDismissalServices {
    try requireNotificationDismissal(context, sceneIsActive: sceneIsActive)
    let saved = context.account
    let account = CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
    let client = ServerNotificationDismissalClient(account: account)
    return NotificationDismissalServices(
      context: context,
      current: { [weak self] in
        self?.notificationsContextIsCurrent(context) == true && sceneIsActive()
          && self?.isUITest == false
      }, invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      dismiss: { [weak self] ids in
        guard let self else { throw AccountNotificationsError.unavailable }
        try await self.checkedNotificationDismissal(
          ids, context: context, sceneIsActive: sceneIsActive,
          authorization: { try await self.credential(saved) },
          dismiss: { credential in
            try await client.dismiss(
              ServerNotificationDismissalSelection(account: account, ids: ids),
              credential: credential)
          })
      })
  }

  func checkedNotificationDismissal(
    _ ids: [String], context: AccountSearchContext, sceneIsActive: @MainActor () -> Bool,
    authorization: @MainActor () async throws -> AccessCredential,
    dismiss: @escaping @Sendable (AccessCredential) async throws ->
      ServerNotificationDismissalReceipt
  ) async throws {
    try requireNotificationDismissal(context, sceneIsActive: sceneIsActive)
    try ServerNotificationDismissalSelection.validateIDs(ids)
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireNotificationDismissal(context, sceneIsActive: sceneIsActive)
      throw error
    }
    try requireNotificationDismissal(context, sceneIsActive: sceneIsActive)
    let receipt: ServerNotificationDismissalReceipt
    do {
      receipt = try await networkMutation {
        try await dismiss(credential)
      } onRetired: { _ in
        ServerNotificationDismissalError.outcomeUncertain
      }
    } catch {
      if (error as? ServerNotificationDismissalError) == .outcomeUncertain { throw error }
      try requireNotificationDismissal(context, sceneIsActive: sceneIsActive)
      throw error
    }
    guard receipt.accountID.utf8.elementsEqual(context.account.id.utf8),
      receipt.server.absoluteString.utf8.elementsEqual(context.account.server.absoluteString.utf8),
      receipt.ids.elementsEqual(ids, by: { $0.utf8.elementsEqual($1.utf8) })
    else { throw ServerNotificationDismissalError.outcomeUncertain }
    do { try requireNotificationDismissal(context, sceneIsActive: sceneIsActive) } catch {
      // The server acknowledgement must not become a known cancellation after context loss.
      throw ServerNotificationDismissalError.outcomeUncertain
    }
  }

  private func requireNotificationDismissal(
    _ context: AccountSearchContext, sceneIsActive: @MainActor () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard notificationsContextIsCurrent(context) else {
      throw AccountNotificationsError.unavailable
    }
    guard !isUITest else { throw AccountNotificationsError.sampleAccount }
    guard sceneIsActive() else { throw CancellationError() }
  }
}
