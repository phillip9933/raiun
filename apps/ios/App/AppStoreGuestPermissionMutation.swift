import Foundation
import RaiunCore

@MainActor
struct GuestPermissionMutationServices {
  let context: GuestPermissionsContext
  let current: @MainActor () -> Bool
  let canBegin: @MainActor () -> Bool
  let mutate:
    @MainActor (GuestPermission, GuestPermissionUpdateDraft?) async throws ->
      GuestPermissionMutationReceipt
}

extension AppStore {
  func guestPermissionMutationServices(
    context: GuestPermissionsContext, canBegin: @escaping @MainActor () -> Bool,
    sceneIsActive: @escaping @MainActor () -> Bool
  ) -> GuestPermissionMutationServices {
    let saved = context.sharing.session.account
    let account = CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
    let item = context.sharing.item
    let space = context.sharing.space
    let client = GuestPermissionMutationClient(account: account)
    return GuestPermissionMutationServices(
      context: context,
      current: { [weak self] in
        self?.guestPermissionsContextIsCurrent(context) == true && self?.isUITest == false
          && sceneIsActive()
      },
      canBegin: canBegin,
      mutate: { [weak self] expected, draft in
        guard let self else { throw AccountGuestPermissionsError.unavailable }
        return try await self.checkedGuestPermissionMutation(
          expected, draft: draft, context: context, sceneIsActive: sceneIsActive,
          authorization: { try await self.credential(saved) },
          mutate: { credential in
            if let draft {
              return try await client.update(
                expected, to: draft, for: item, in: space, credential: credential)
            }
            return try await client.revoke(expected, for: item, in: space, credential: credential)
          })
      })
  }

  func checkedGuestPermissionMutation(
    _ expected: GuestPermission, draft: GuestPermissionUpdateDraft?,
    context: GuestPermissionsContext,
    sceneIsActive: @MainActor () -> Bool,
    authorization: @MainActor () async throws -> AccessCredential,
    mutate: @escaping @Sendable (AccessCredential) async throws -> GuestPermissionMutationReceipt
  ) async throws -> GuestPermissionMutationReceipt {
    try requireGuestMutation(context, sceneIsActive: sceneIsActive)
    guard GuestPermissionsContext.validID(expected.id) else {
      throw GuestPermissionMutationError.invalidDraft
    }
    if let draft { try draft.validate() }
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireGuestMutation(context, sceneIsActive: sceneIsActive)
      throw error
    }
    try requireGuestMutation(context, sceneIsActive: sceneIsActive)
    if let draft { try draft.validate() }
    let receipt: GuestPermissionMutationReceipt
    do {
      receipt = try await networkMutation {
        try await mutate(credential)
      } onRetired: { _ in
        GuestPermissionMutationError.outcomeUncertain
      }
    } catch {
      if (error as? GuestPermissionMutationError) == .outcomeUncertain { throw error }
      try requireGuestMutation(context, sceneIsActive: sceneIsActive)
      throw error
    }
    guard context.accepts(receipt, expected: expected, draft: draft) else {
      throw GuestPermissionMutationError.outcomeUncertain
    }
    do { try requireGuestMutation(context, sceneIsActive: sceneIsActive) } catch {
      throw GuestPermissionMutationError.outcomeUncertain
    }
    return receipt
  }

  private func requireGuestMutation(
    _ context: GuestPermissionsContext, sceneIsActive: @MainActor () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard guestPermissionsContextIsCurrent(context) else {
      throw AccountGuestPermissionsError.unavailable
    }
    guard !isUITest else { throw AccountGuestPermissionsError.sampleAccount }
    guard sceneIsActive() else { throw CancellationError() }
  }
}
