import Combine
import Foundation
import RaiunCore

struct TrashContext: Identifiable {
  let id = UUID()
  let session: AccountSearchContext
  let space: CloudSpace

  func accepts(_ listing: TrashListing) -> Bool {
    listing.accountID.utf8.elementsEqual(session.account.id.utf8)
      && Self.sameSpace(listing.space, space)
      && listing.entries.allSatisfy {
        $0.accountID.utf8.elementsEqual(session.account.id.utf8)
          && $0.spaceID.utf8.elementsEqual(space.id.utf8)
      }
  }

  static func sameSpace(_ lhs: CloudSpace, _ rhs: CloudSpace) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8)
      && lhs.rootItemID.utf8.elementsEqual(rhs.rootItemID.utf8)
      && lhs.davRoot.absoluteString.utf8.elementsEqual(rhs.davRoot.absoluteString.utf8)
  }
}

enum AccountTrashError: Error, Equatable, LocalizedError {
  case unavailable, sampleAccount

  var errorDescription: String? {
    switch self {
    case .unavailable: "This account or Space changed. Close Deleted files and open it again."
    case .sampleAccount: "These are sample files. Deleted files needs a connected server."
    }
  }
}

@MainActor
struct TrashServices {
  let context: TrashContext
  let current: @MainActor () -> Bool
  let invalidations: AnyPublisher<Void, Never>
  let inventory: @MainActor () async throws -> TrashListing
}

extension AppStore {
  func trashContext() -> TrashContext? {
    guard let session = searchContext(), let space = selectedSpace,
      spaces.contains(where: { TrashContext.sameSpace($0, space) })
    else { return nil }
    let context = TrashContext(session: session, space: space)
    return trashContextIsCurrent(context) ? context : nil
  }

  func trashContextIsCurrent(_ context: TrashContext) -> Bool {
    let account = context.session.account
    return !loading && searchContextIsCurrent(context.session)
      && selectedAccount?.id.utf8.elementsEqual(account.id.utf8) == true
      && selectedAccount?.server.absoluteString.utf8.elementsEqual(
        account.server.absoluteString.utf8)
        == true
      && accounts.contains(where: {
        $0 == account && $0.id.utf8.elementsEqual(account.id.utf8)
          && $0.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
      })
      && selectedSpace.map({ TrashContext.sameSpace($0, context.space) }) == true
      && spaces.contains(where: { TrashContext.sameSpace($0, context.space) })
  }

  func trashServices(context: TrashContext) throws -> TrashServices {
    try requireTrash(context)
    guard !isUITest else { throw AccountTrashError.sampleAccount }
    let saved = context.session.account
    let client = TrashClient(
      account: CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName))
    let space = context.space
    return TrashServices(
      context: context,
      current: { self.trashContextIsCurrent(context) },
      // Invalidate before any browser/account publication. This deliberately also
      // closes admission for unrelated AppStore changes instead of retaining stale metadata.
      invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      inventory: {
        try await self.checkedTrashInventory(
          context: context, authorization: { try await self.credential(saved) },
          inventory: { try await client.inventory(in: space, credential: $0) })
      })
  }

  /// Both awaits are admission boundaries. The existing registry owns network cancellation.
  func checkedTrashInventory(
    context: TrashContext,
    authorization: @MainActor () async throws -> AccessCredential,
    inventory: @escaping @Sendable (AccessCredential) async throws -> TrashListing
  ) async throws -> TrashListing {
    try requireTrash(context)
    guard !isUITest else { throw AccountTrashError.sampleAccount }
    let readTicket = try trashPurges.beginRead(context)
    let credential = try await authorization()
    try requireTrash(context)
    let listing = try await network { try await inventory(credential) }
    try requireTrash(context)
    guard context.accepts(listing) else { throw CloudError.invalidResponse }
    try trashPurges.finishRead(readTicket)
    try requireTrash(context)
    return listing
  }

  @discardableResult
  func permanentlyDeleteTrash(
    _ entry: TrashEntry, listing: TrashListing, context: TrashContext
  ) throws -> Task<Void, Never> {
    let saved = context.session.account
    let client = TrashPurgeClient(
      account: CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName))
    return try checkedTrashPurge(
      entry, listing: listing, context: context,
      authorization: { try await self.credential(saved) },
      purge: { try await client.permanentlyDelete(entry, from: listing, credential: $0) })
  }

  /// The AppStore owns the outer task through authorization, real network completion and refusal.
  func checkedTrashPurge(
    _ entry: TrashEntry, listing: TrashListing, context: TrashContext,
    authorization: @escaping @MainActor () async throws -> AccessCredential,
    purge: @escaping @Sendable (AccessCredential) async throws -> TrashPurgeAcknowledgement
  ) throws -> Task<Void, Never> {
    try requireTrash(context)
    guard !isUITest else { throw AccountTrashError.sampleAccount }
    guard context.accepts(listing),
      entry.accountID.utf8.elementsEqual(context.session.account.id.utf8),
      entry.spaceID.utf8.elementsEqual(context.space.id.utf8),
      listing.entries.filter({ $0.id.utf8.elementsEqual(entry.id.utf8) }).count == 1
    else { throw TrashPurgeError.staleTarget }
    return try trashPurges.start(
      context: context, current: { self.trashContextIsCurrent(context) },
      invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      operation: { dispatch in
        try self.requireTrash(context)
        let credential = try await authorization()
        try self.requireTrash(context)
        dispatch()
        let acknowledgement = try await self.network { try await purge(credential) }
        try self.requireTrash(context)
        guard acknowledgement.accountID.utf8.elementsEqual(context.session.account.id.utf8),
          acknowledgement.spaceID.utf8.elementsEqual(context.space.id.utf8),
          acknowledgement.entryID.utf8.elementsEqual(entry.id.utf8)
        else { throw TrashPurgeError.outcomeUncertain }
      })
  }

  private func requireTrash(_ context: TrashContext) throws {
    try Task.checkCancellation()
    guard trashContextIsCurrent(context) else { throw AccountTrashError.unavailable }
  }
}
