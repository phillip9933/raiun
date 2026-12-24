import Combine
import Foundation
import RaiunCore

struct TrashContext: Identifiable, Sendable {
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

struct TrashRestoreOwner: Sendable {
  let scene: AppLockSceneState.ID
  private let revision: UUID
  private let admission: AppLockController.Admission

  @MainActor
  init(scene: AppLockSceneState.ID, appLock: AppLockController) throws {
    guard let revision = appLock.ownerSceneRevision(scene) else { throw CancellationError() }
    self.scene = scene
    self.revision = revision
    admission = try appLock.captureAdmission()
  }

  @MainActor
  func isCurrent(in appLock: AppLockController) -> Bool {
    appLock.ownerSceneRevision(scene) == revision && appLock.accepts(admission)
  }
}

struct TrashRestoreReview: Sendable {
  let contextID: UUID
  let revision: UUID
  let owner: TrashRestoreOwner
  let entry: TrashEntry
  let offer: TrashUniqueRestoreOffer
}

extension AppStore {
  func prepareRestore(
    _ entry: TrashEntry, listing: TrashListing, context: TrashContext, scene: AppLockSceneState.ID
  ) async throws -> TrashRestoreReview {
    try requireTrash(context)
    guard !isUITest, context.accepts(listing),
      TrashPurgeClient.containsExactEntry(entry, in: listing),
      trashPurges.state(for: context) == .ready
    else { throw AccountTrashError.unavailable }
    let owner = try TrashRestoreOwner(scene: scene, appLock: appLock)
    let revision = trashPurges.revision
    let saved = context.session.account
    let client = TrashRestoreClient(
      account: CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName))
    let credential = try await credential(saved)
    try requireRestoreReview(context, revision: revision, owner: owner)
    let offer = try await network {
      try await client.prepareUniqueName(entry, from: listing, credential: credential) {
        try await self.requireRestoreReview(context, revision: revision, owner: owner)
      }
    }
    try requireRestoreReview(context, revision: revision, owner: owner)
    guard offer.entryID.utf8.elementsEqual(entry.id.utf8) else {
      throw TrashRestoreError.staleTarget
    }
    return TrashRestoreReview(
      contextID: context.id, revision: revision, owner: owner, entry: entry, offer: offer)
  }

  private func requireRestoreOwner(_ context: TrashContext, owner: TrashRestoreOwner) throws {
    try requireTrash(context)
    guard owner.isCurrent(in: appLock) else { throw CancellationError() }
  }

  private func requireRestoreReview(
    _ context: TrashContext, revision: UUID, owner: TrashRestoreOwner
  ) throws {
    try requireRestoreOwner(context, owner: owner)
    guard trashPurges.revision == revision, trashPurges.state(for: context) == .ready else {
      throw AccountTrashPurgeError.refreshRequired
    }
  }

  @discardableResult
  func restoreTrash(
    _ review: TrashRestoreReview, listing: TrashListing, context: TrashContext,
    scene: AppLockSceneState.ID
  ) throws -> Task<Void, Never> {
    try requireRestoreReview(context, revision: review.revision, owner: review.owner)
    guard !isUITest, review.owner.scene == scene, review.contextID == context.id,
      context.accepts(listing),
      TrashPurgeClient.containsExactEntry(review.entry, in: listing)
    else { throw AccountTrashError.unavailable }
    let saved = context.session.account
    let client = TrashRestoreClient(
      account: CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName))
    return try checkedTrashRestore(
      context: context, owner: review.owner, authorization: { try await self.credential(saved) },
      restore: { credential, beforeMove, requireCurrent in
        let restored = try await client.restore(
          review.offer, credential: credential, beforeMove: beforeMove,
          requireCurrent: requireCurrent)
        guard restored.accountID.utf8.elementsEqual(saved.id.utf8),
          restored.spaceID.utf8.elementsEqual(context.space.id.utf8),
          restored.entryID.utf8.elementsEqual(review.entry.id.utf8),
          restored.item.name.utf8.elementsEqual(review.offer.filename.utf8)
        else { throw TrashRestoreError.outcomeUncertain }
      })
  }

  func checkedTrashRestore(
    context: TrashContext, owner: TrashRestoreOwner,
    authorization: @escaping @MainActor () async throws -> AccessCredential,
    restore: @escaping @Sendable (
      AccessCredential, @escaping @Sendable () async throws -> Void,
      @escaping @Sendable () async throws -> Void
    ) async throws -> Void
  ) throws -> Task<Void, Never> {
    let requireCurrent: @MainActor @Sendable () throws -> Void = {
      try self.requireRestoreOwner(context, owner: owner)
    }
    try requireCurrent()
    guard !isUITest else { throw AccountTrashError.sampleAccount }
    let ownerInvalidation = appLock.objectWillChange
      .filter { _ in !owner.isCurrent(in: self.appLock) }.map { _ in () }
    return try trashPurges.start(
      context: context, selected: 1, restoring: true,
      current: { self.trashContextIsCurrent(context) && owner.isCurrent(in: self.appLock) },
      invalidations: objectWillChange.map { _ in () }.merge(with: ownerInvalidation)
        .eraseToAnyPublisher(),
      operation: { dispatch, acknowledge in
        try requireCurrent()
        let credential = try await authorization()
        try requireCurrent()
        try await self.network {
          try await restore(
            credential,
            {
              try await requireCurrent()
              await dispatch()
            },
            { try await requireCurrent() })
        }
        try requireCurrent()
        acknowledge()
      })
  }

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
    try permanentlyDeleteTrash([entry], listing: listing, context: context)
  }

  @discardableResult
  func permanentlyDeleteTrash(
    _ entries: [TrashEntry], listing: TrashListing, context: TrashContext
  ) throws -> Task<Void, Never> {
    let saved = context.session.account
    let client = TrashPurgeClient(
      account: CloudAccount(id: saved.id, server: saved.server, displayName: saved.displayName))
    return try checkedTrashPurge(
      entries, listing: listing, context: context,
      authorization: { try await self.credential(saved) },
      purge: { entry, credential in
        try await client.permanentlyDelete(entry, from: listing, credential: credential)
      })
  }

  func checkedTrashPurge(
    _ entry: TrashEntry, listing: TrashListing, context: TrashContext,
    authorization: @escaping @MainActor () async throws -> AccessCredential,
    purge: @escaping @Sendable (AccessCredential) async throws -> TrashPurgeAcknowledgement
  ) throws -> Task<Void, Never> {
    try checkedTrashPurge(
      [entry], listing: listing, context: context, authorization: authorization,
      purge: { _, credential in try await purge(credential) })
  }

  /// One confirmation owns one serial attempt and a refresh barrier, including actual completion.
  func checkedTrashPurge(
    _ entries: [TrashEntry], listing: TrashListing, context: TrashContext,
    authorization: @escaping @MainActor () async throws -> AccessCredential,
    purge: @escaping @Sendable (TrashEntry, AccessCredential) async throws ->
      TrashPurgeAcknowledgement
  ) throws -> Task<Void, Never> {
    try requireTrash(context)
    guard !isUITest else { throw AccountTrashError.sampleAccount }
    guard (1...TrashPurgeCoordinator.maximumBatchItems).contains(entries.count) else {
      throw AccountTrashPurgeError.invalidSelection
    }
    let accountID = context.session.account.id
    let spaceID = context.space.id
    guard context.accepts(listing), Set(entries.map { Data($0.id.utf8) }).count == entries.count,
      entries.allSatisfy({ entry in
        entry.accountID.utf8.elementsEqual(accountID.utf8)
          && entry.spaceID.utf8.elementsEqual(spaceID.utf8)
          && TrashPurgeClient.containsExactEntry(entry, in: listing)
      })
    else { throw TrashPurgeError.staleTarget }
    return try trashPurges.start(
      context: context, selected: entries.count, current: { self.trashContextIsCurrent(context) },
      invalidations: objectWillChange.map { _ in () }.eraseToAnyPublisher(),
      operation: { dispatch, acknowledge in
        try self.requireTrash(context)
        let credential = try await authorization()
        for entry in entries {
          try self.requireTrash(context)
          dispatch()
          let acknowledgement = try await self.network { try await purge(entry, credential) }
          try self.requireTrash(context)
          guard acknowledgement.accountID.utf8.elementsEqual(accountID.utf8),
            acknowledgement.spaceID.utf8.elementsEqual(spaceID.utf8),
            acknowledgement.entryID.utf8.elementsEqual(entry.id.utf8)
          else { throw TrashPurgeError.outcomeUncertain }
          acknowledge()
        }
      })
  }

  private func requireTrash(_ context: TrashContext) throws {
    try Task.checkCancellation()
    guard trashContextIsCurrent(context) else { throw AccountTrashError.unavailable }
  }
}
