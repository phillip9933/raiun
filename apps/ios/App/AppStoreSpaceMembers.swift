import Combine
import Foundation
import RaiunCore
import UIKit

enum SpaceMembersError: Error, Equatable, LocalizedError {
  case unavailable, sampleAccount

  var errorDescription: String? {
    switch self {
    case .unavailable: "This project Space changed. Close Space members and open it again."
    case .sampleAccount: "These are sample files. Space members need a connected account."
    }
  }
}

struct SpaceMembersContext: Identifiable, Sendable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace
  var vault: EncryptedSpaceMembership?

  func accepts(_ listing: SpaceMembersListing) -> Bool {
    listing.accountID.utf8.elementsEqual(session.account.id.utf8)
      && Self.sameSpace(listing.space, space)
  }

  // The fresh client independently verifies project classification. Its returned Space need not
  // retain the optional discovery hint, which is only used to show this screen's entry.
  static func sameSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
      && lhs.rootItemID.utf8.elementsEqual(rhs.rootItemID.utf8)
      && lhs.davRoot.absoluteString.utf8.elementsEqual(rhs.davRoot.absoluteString.utf8)
  }
}

@MainActor
struct SpaceMemberInvitationServices {
  let search:
    @MainActor (SpaceMembersListing, String, SpaceMember.Kind) async throws
      -> [SpaceMemberInviteRecipient]
  let send: @MainActor (SpaceMemberInvitation) async throws -> SpaceMembersListing
}

@MainActor
struct SpaceMembersServices {
  let current: @MainActor () -> Bool
  let invalidations: AnyPublisher<Void, Never>
  let list: @MainActor () async throws -> SpaceMembersListing
  let changeRole: (@MainActor (SpaceMemberRoleChange) async throws -> SpaceMembersListing)?
  let invitation: SpaceMemberInvitationServices?
  let removeMember: (@MainActor (SpaceMemberRemoval) async throws -> SpaceMembersListing)?

  init(
    current: @escaping @MainActor () -> Bool, invalidations: AnyPublisher<Void, Never>,
    list: @escaping @MainActor () async throws -> SpaceMembersListing,
    changeRole: (@MainActor (SpaceMemberRoleChange) async throws -> SpaceMembersListing)? = nil,
    invitation: SpaceMemberInvitationServices? = nil,
    removeMember: (@MainActor (SpaceMemberRemoval) async throws -> SpaceMembersListing)? = nil
  ) {
    self.current = current
    self.invalidations = invalidations
    self.list = list
    self.changeRole = changeRole
    self.invitation = invitation
    self.removeMember = removeMember
  }
}

extension AppStore {
  func spaceMembersContext() -> SpaceMembersContext? {
    guard let session = searchContext(), let space = selectedSpace, space.isProject == true,
      spaces.contains(where: { $0.isProject == true && SpaceMembersContext.sameSpace($0, space) })
    else { return nil }
    let context = SpaceMembersContext(session: session, space: space)
    return spaceMembersContextIsCurrent(context) ? context : nil
  }

  func spaceMembersContextIsCurrent(_ context: SpaceMembersContext) -> Bool {
    if let vault = context.vault {
      #if RAIUN_VAULT_LINKED
        return !loading && searchContextIsCurrent(context.session)
          && SpaceMembersContext.sameSpace(context.space, vault.space)
          && encryptedSpaceBrowser.canManageMembers(vault, in: self)
      #else
        return false
      #endif
    }
    return !loading && searchContextIsCurrent(context.session) && context.space.isProject == true
      && selectedAccount.map({ Self.sameMembersAccount($0, context.session.account) }) == true
      && accounts.contains(where: { Self.sameMembersAccount($0, context.session.account) })
      && selectedSpace.map({
        $0.isProject == true && SpaceMembersContext.sameSpace($0, context.space)
      }) == true
      && spaces.contains(where: {
        $0.isProject == true && SpaceMembersContext.sameSpace($0, context.space)
      })
  }

  func spaceMembersServices(
    context: SpaceMembersContext, sceneIsActive: @escaping @MainActor @Sendable () -> Bool,
    ownerScene: AppLockSceneState.ID? = nil
  ) throws -> SpaceMembersServices {
    try requireSpaceMembers(context, sceneIsActive: sceneIsActive)
    let account = context.session.account
    let space = context.space
    let cloudAccount = CloudAccount(
      id: account.id, server: account.server, displayName: account.displayName)
    let client = SpaceMembersClient(account: cloudAccount, vault: context.vault)
    let admission = spaceMemberActionAdmission(
      context: context, sceneIsActive: sceneIsActive, ownerScene: ownerScene)
    return SpaceMembersServices(
      current: { self.spaceMembersContextIsCurrent(context) && sceneIsActive() && !self.isUITest },
      invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      list: {
        try await self.checkedSpaceMembers(
          context: context, sceneIsActive: sceneIsActive,
          authorization: { try await self.credential(account) },
          list: { credential in
            try await client.list(in: space, credential: credential) {
              try await self.requireSpaceMembers(context, sceneIsActive: sceneIsActive)
            }
          })
      },
      changeRole: admission.map { requireCurrent in
        spaceMemberRoleUpdater(client: client, context: context, requireCurrent: requireCurrent)
      },
      invitation: admission.map { requireCurrent in
        spaceMemberInviter(
          client: client, directory: SpaceMemberInviteDirectoryClient(account: cloudAccount),
          context: context, requireCurrent: requireCurrent)
      },
      removeMember: admission.map { requireCurrent in
        spaceMemberRemover(client: client, context: context, requireCurrent: requireCurrent)
      })
  }

  private func spaceMemberActionAdmission(
    context: SpaceMembersContext, sceneIsActive: @escaping @MainActor @Sendable () -> Bool,
    ownerScene: AppLockSceneState.ID?
  ) -> (@MainActor @Sendable () throws -> Void)? {
    guard let ownerScene, let revision = appLock.ownerSceneRevision(ownerScene),
      let admission = try? appLock.captureAdmission()
    else { return nil }
    return {
      try self.requireSpaceMembers(context, sceneIsActive: sceneIsActive)
      guard self.appLock.accepts(admission),
        self.appLock.ownerSceneRevision(ownerScene) == revision,
        UIApplication.shared.applicationState == .active,
        UIApplication.shared.isProtectedDataAvailable
      else { throw CancellationError() }
    }
  }

  private func spaceMemberRoleUpdater(
    client: SpaceMembersClient, context: SpaceMembersContext,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) -> @MainActor (SpaceMemberRoleChange) async throws -> SpaceMembersListing {
    return { change in
      try requireCurrent()
      guard SpaceMembersContext.sameSpace(change.space, context.space) else {
        throw SpaceMemberRoleChangeError.changed
      }
      let credential = try await self.credential(context.session.account)
      try requireCurrent()
      let updated = try await self.networkMutation(
        {
          try await client.updateRole(
            change, credential: credential, requireCurrent: { try await requireCurrent() })
        }, onRetired: { _ in SpaceMemberRoleChangeError.outcomeUncertain })
      do {
        try requireCurrent()
        guard context.accepts(updated) else { throw SpaceMembersError.unavailable }
        return updated
      } catch {
        throw SpaceMemberRoleChangeError.outcomeUncertain
      }
    }
  }

  private func spaceMemberRemover(
    client: SpaceMembersClient, context: SpaceMembersContext,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) -> @MainActor (SpaceMemberRemoval) async throws -> SpaceMembersListing {
    { removal in
      try requireCurrent()
      guard SpaceMembersContext.sameSpace(removal.space, context.space) else {
        throw SpaceMemberRemovalError.changed
      }
      let credential = try await self.credential(context.session.account)
      try requireCurrent()
      let updated = try await self.networkMutation(
        {
          try await client.removeMember(
            removal, credential: credential, requireCurrent: { try await requireCurrent() })
        }, onRetired: { _ in SpaceMemberRemovalError.outcomeUncertain })
      do {
        try requireCurrent()
        guard context.accepts(updated) else { throw SpaceMembersError.unavailable }
        return updated
      } catch {
        throw SpaceMemberRemovalError.outcomeUncertain
      }
    }
  }

  private func spaceMemberInviter(
    client: SpaceMembersClient, directory: SpaceMemberInviteDirectoryClient,
    context: SpaceMembersContext, requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) -> SpaceMemberInvitationServices {
    SpaceMemberInvitationServices(
      search: { listing, query, kind in
        try requireCurrent()
        guard context.accepts(listing), listing.canInviteMember
        else { throw SpaceMemberInvitationError.changed }
        let credential = try await self.credential(context.session.account)
        try requireCurrent()
        let recipients = try await self.network {
          try await directory.search(
            query: query, kind: kind, in: listing, credential: credential,
            requireCurrent: { try await requireCurrent() })
        }
        try requireCurrent()
        return recipients
      },
      send: { invitation in
        try requireCurrent()
        guard SpaceMembersContext.sameSpace(invitation.space, context.space) else {
          throw SpaceMemberInvitationError.changed
        }
        let credential = try await self.credential(context.session.account)
        try requireCurrent()
        let updated = try await self.networkMutation(
          {
            try await client.inviteMember(
              invitation, credential: credential, directory: directory,
              requireCurrent: { try await requireCurrent() })
          }, onRetired: { _ in SpaceMemberInvitationError.outcomeUncertain })
        do {
          try requireCurrent()
          guard context.accepts(updated) else { throw SpaceMembersError.unavailable }
          return updated
        } catch { throw SpaceMemberInvitationError.outcomeUncertain }
      })
  }

  func checkedSpaceMembers(
    context: SpaceMembersContext, sceneIsActive: @MainActor () -> Bool,
    authorization: @MainActor () async throws -> AccessCredential,
    list: @escaping @Sendable (AccessCredential) async throws -> SpaceMembersListing
  ) async throws -> SpaceMembersListing {
    try requireSpaceMembers(context, sceneIsActive: sceneIsActive)
    let credential: AccessCredential
    do { credential = try await authorization() } catch {
      try requireSpaceMembers(context, sceneIsActive: sceneIsActive)
      throw error
    }
    try requireSpaceMembers(context, sceneIsActive: sceneIsActive)
    let listing: SpaceMembersListing
    do { listing = try await network { try await list(credential) } } catch {
      try requireSpaceMembers(context, sceneIsActive: sceneIsActive)
      throw error
    }
    try requireSpaceMembers(context, sceneIsActive: sceneIsActive)
    guard context.accepts(listing) else { throw SpaceMembersError.unavailable }
    return listing
  }

  private static func sameMembersAccount(_ lhs: SavedAccount, _ rhs: SavedAccount) -> Bool {
    lhs == rhs && lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.server.absoluteString.utf8.elementsEqual(rhs.server.absoluteString.utf8)
      && lhs.username.utf8.elementsEqual(rhs.username.utf8)
      && lhs.displayName.utf8.elementsEqual(rhs.displayName.utf8)
  }

  private func requireSpaceMembers(
    _ context: SpaceMembersContext, sceneIsActive: @MainActor () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard spaceMembersContextIsCurrent(context) else { throw SpaceMembersError.unavailable }
    guard !isUITest else { throw SpaceMembersError.sampleAccount }
    guard sceneIsActive() else { throw CancellationError() }
  }
}
