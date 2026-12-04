import Combine
import Foundation
import RaiunCore

enum AccountNotificationsError: Error, Equatable, LocalizedError {
  case unavailable, sampleAccount

  var errorDescription: String? {
    switch self {
    case .unavailable: "This account changed. Close Notifications and open it again."
    case .sampleAccount: "These are sample files. Notifications need a connected account."
    }
  }
}

@MainActor
struct NotificationsServices {
  let current: @MainActor () -> Bool
  let invalidations: AnyPublisher<Void, Never>
  let list: @MainActor () async throws -> [ServerNotification]
}

extension AppStore {
  func notificationsContext() -> AccountSearchContext? { searchContext() }

  func notificationsContextIsCurrent(_ context: AccountSearchContext) -> Bool {
    !loading && searchContextIsCurrent(context)
      && selectedAccount.map({ Self.sameNotificationsAccount($0, context.account) }) == true
      && accounts.contains(where: { Self.sameNotificationsAccount($0, context.account) })
  }

  func notificationsServices(
    context: AccountSearchContext, sceneIsActive: @escaping @MainActor () -> Bool
  ) throws -> NotificationsServices {
    try requireNotifications(context, sceneIsActive: sceneIsActive)
    let account = context.account
    let client = ServerNotificationsClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
    return NotificationsServices(
      current: { self.notificationsContextIsCurrent(context) && sceneIsActive() && !self.isUITest },
      invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      list: {
        try await self.checkedNotifications(
          context: context, sceneIsActive: sceneIsActive,
          authorization: { try await self.credential(account) },
          list: { try await client.list(credential: $0) })
      })
  }

  /// Uses the existing account request registry; no credential or fixture is supplied implicitly.
  func checkedNotifications(
    context: AccountSearchContext, sceneIsActive: @MainActor () -> Bool,
    authorization: @MainActor () async throws -> AccessCredential,
    list: @escaping @Sendable (AccessCredential) async throws -> [ServerNotification]
  ) async throws -> [ServerNotification] {
    try requireNotifications(context, sceneIsActive: sceneIsActive)
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireNotifications(context, sceneIsActive: sceneIsActive)
      throw error
    }
    try requireNotifications(context, sceneIsActive: sceneIsActive)
    let rows: [ServerNotification]
    do { rows = try await network { try await list(credential) } } catch {
      try requireNotifications(context, sceneIsActive: sceneIsActive)
      throw error
    }
    try requireNotifications(context, sceneIsActive: sceneIsActive)
    return rows
  }

  private func requireNotifications(
    _ context: AccountSearchContext, sceneIsActive: @MainActor () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard notificationsContextIsCurrent(context) else {
      throw AccountNotificationsError.unavailable
    }
    guard !isUITest else { throw AccountNotificationsError.sampleAccount }
    guard sceneIsActive() else { throw CancellationError() }
  }

  private static func sameNotificationsAccount(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs == rhs && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.server.absoluteString.utf8.elementsEqual(rhs.server.absoluteString.utf8)
      && lhs.username.utf8.elementsEqual(rhs.username.utf8)
      && lhs.displayName.utf8.elementsEqual(rhs.displayName.utf8)
  }
}
