import Foundation
import RaiunCore

@MainActor
struct GuestInvitationCreateServices {
  let context: GuestPermissionsContext
  let current: @MainActor () -> Bool
  let canBegin: @MainActor () -> Bool
  let create: @MainActor (GuestInvitationCreateDraft) async throws -> GuestInvitationCreateReceipt
  let refresh: @MainActor (UUID) async -> GuestInventoryObservation?
}

extension AppStore {
  func guestInvitationCreateServices(
    context: GuestPermissionsContext, canBegin: @escaping @MainActor () -> Bool,
    refresh: @escaping @MainActor (UUID) async -> GuestInventoryObservation?
  ) -> GuestInvitationCreateServices {
    let saved = context.sharing.session.account
    let account = CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName)
    let item = context.sharing.item
    let space = context.sharing.space
    let client = GuestInvitationCreateClient(account: account)
    return GuestInvitationCreateServices(
      context: context,
      current: { [weak self] in self?.guestPermissionsContextIsCurrent(context) == true },
      canBegin: canBegin,
      create: { draft in
        try await self.checkedGuestInvitationCreate(
          draft, context: context, authorization: { try await self.credential(saved) },
          create: { try await client.create(draft, for: item, in: space, credential: $0) })
      }, refresh: refresh)
  }

  func checkedGuestInvitationCreate(
    _ draft: GuestInvitationCreateDraft, context: GuestPermissionsContext,
    authorization: @MainActor () async throws -> AccessCredential,
    create: @escaping @Sendable (AccessCredential) async throws -> GuestInvitationCreateReceipt
  ) async throws -> GuestInvitationCreateReceipt {
    try requireGuestInvitationContext(context)
    guard !isUITest else { throw AccountGuestPermissionsError.sampleAccount }
    try draft.validate()
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireGuestInvitationContext(context)
      throw error
    }
    try requireGuestInvitationContext(context)
    try draft.validate()
    let receipt: GuestInvitationCreateReceipt
    do {
      receipt = try await networkMutation {
        try await create(credential)
      } onRetired: { receipt in
        guestInvitationReconciliationError(receipt, context: context, draft: draft)
      }
    } catch {
      // A context change cannot hide an acknowledgement or an uncertain POST.
      if error is GuestInvitationLateAcknowledgement
        || (error as? GuestInvitationCreateError) == .outcomeUncertain
      {
        throw error
      }
      try requireGuestInvitationContext(context)
      throw error
    }
    guard context.accepts(receipt, draft: draft) else {
      throw GuestInvitationCreateError.outcomeUncertain
    }
    do { try requireGuestInvitationContext(context) } catch {
      throw guestInvitationReconciliationError(receipt, context: context, draft: draft)
    }
    return receipt
  }

  private func guestInvitationReconciliationError(
    _ receipt: GuestInvitationCreateReceipt, context: GuestPermissionsContext,
    draft: GuestInvitationCreateDraft
  ) -> any Error {
    guard context.accepts(receipt, draft: draft), let match = GuestInvitationReceiptMatch(receipt)
    else { return GuestInvitationCreateError.outcomeUncertain }
    // Preserve only a nonsecret reconciliation receipt, never old-account display data.
    return GuestInvitationLateAcknowledgement(
      target: GuestInvitationTarget(context), receipt: match)
  }

  private func requireGuestInvitationContext(_ context: GuestPermissionsContext) throws {
    try Task.checkCancellation()
    guard guestPermissionsContextIsCurrent(context) else {
      throw AccountGuestPermissionsError.unavailable
    }
  }
}
